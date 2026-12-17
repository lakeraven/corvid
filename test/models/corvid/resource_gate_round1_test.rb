# frozen_string_literal: true

require "test_helper"

# corvid#334 gate round 1: findings reproduced as failing tests before the fix.
# - occupied could be overwritten by a plain update on a stale copy, undoing
#   concurrent claims (lost update);
# - a successful claim!/release! re-read the row without the tenant filter and
#   could raise after the unit had already moved;
# - capacity above the integer column raised a RangeError instead of a
#   validation error;
# - a destroyed record was reported as unsaved (ArgumentError) instead of gone;
# - the database accepted a whitespace-only identifier the model refuses.
class Corvid::ResourceGateRound1Test < ActiveSupport::TestCase
  TENANT = "tnt_334_g1"
  FACILITY = "fac_334_g1"

  setup { Corvid::ResourceTypeRegistry.reset! }
  teardown { Corvid::ResourceTypeRegistry.reset! }

  def create_resource(identifier: "res_334_g1", capacity: 3, occupied: 0)
    Corvid::Resource.create!(facility_identifier: FACILITY, resource_identifier: identifier,
                             resource_type: "treatment_bed", capacity: capacity, occupied: occupied)
  end

  def db_occupied(id)
    Corvid::Resource.unscoped.where(id: id).pick(:occupied)
  end

  test "occupied cannot be overwritten by update on a stale copy" do
    with_tenant(TENANT) do
      created = create_resource(capacity: 3, occupied: 1)
      stale = Corvid::Resource.find(created.id)
      Corvid::Resource.find(created.id).claim!(2)

      assert_raises(ActiveRecord::ActiveRecordError) { stale.update(occupied: 0) }
      assert_equal 3, db_occupied(created.id)
    end
  end

  test "occupied cannot be overwritten with update_columns" do
    with_tenant(TENANT) do
      created = create_resource(capacity: 3, occupied: 2)
      assert_raises(ActiveRecord::ActiveRecordError) { created.update_columns(occupied: 0) }
      assert_equal 2, db_occupied(created.id)
    end
  end

  test "occupied can still be set when the resource is created" do
    with_tenant(TENANT) do
      assert_equal 2, create_resource(capacity: 3, occupied: 2).occupied
    end
  end

  test "a successful claim! makes no unfiltered read of the row afterwards" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 3)
      selects = []
      callback = lambda do |*, payload|
        sql = payload[:sql]
        selects << sql if sql =~ /\ASELECT/i && sql.include?("corvid_resources") && !sql.include?("tenant_identifier")
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { resource.claim! }

      assert_empty selects
      assert_equal 1, resource.occupied
      assert_equal 1, db_occupied(resource.id)
      refute resource.changed?
    end
  end

  test "a successful release! leaves the record in step with the database" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 3, occupied: 2)
      before = resource.updated_at
      travel 1.minute do
        assert_equal true, resource.release!(2)
      end
      assert_equal 0, resource.occupied
      assert_operator resource.updated_at, :>, before
      refute resource.changed?
    end
  end

  test "capacity above the integer column is a validation error, not an exception" do
    with_tenant(TENANT) do
      resource = Corvid::Resource.new(facility_identifier: FACILITY, resource_identifier: "res_334_big",
                                      resource_type: "treatment_bed", capacity: 2**31)
      refute resource.save
      assert resource.errors[:capacity].any?
    end
  end

  test "claim! on a destroyed record raises RecordNotFound" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 3)
      resource.destroy!
      assert_raises(ActiveRecord::RecordNotFound) { resource.claim! }
      assert_raises(ActiveRecord::RecordNotFound) { resource.release! }
    end
  end

  test "database refuses whitespace-only identifiers" do
    with_tenant(TENANT) { assert_whitespace_refused }
  end

  def assert_whitespace_refused
    [ "\t", "\n", " \t " ].each do |blank|
      assert_raises(ActiveRecord::StatementInvalid, "resource_identifier #{blank.inspect}") do
        ActiveRecord::Base.transaction(requires_new: true) do
          Corvid::Resource.insert_all!([ { tenant_identifier: TENANT, resource_identifier: blank,
                                           resource_type: "treatment_bed", capacity: 1, occupied: 0 } ])
        end
      end
      assert_raises(ActiveRecord::StatementInvalid, "tenant_identifier #{blank.inspect}") do
        ActiveRecord::Base.transaction(requires_new: true) do
          # Raw SQL: insert_all! would apply the default scope's tenant over this one.
          ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([
            "INSERT INTO corvid_resources (tenant_identifier, resource_identifier, resource_type, capacity, " \
            "occupied, created_at, updated_at) VALUES (?, 'res_334_ws', 'treatment_bed', 1, 0, now(), now())", blank
          ]))
        end
      end
    end
  end

  # Gate round 2: the conditional UPDATE must bypass and clear the query cache,
  # which Rails turns on for every request and job.
  test "under the query cache, repeated claims at the same instant each move a unit" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 5)
      freeze_time do
        Corvid::Resource.cache do
          assert_equal true, resource.claim!
          assert_equal true, resource.claim!
          assert_equal 2, db_occupied(resource.id)
          assert_equal 2, Corvid::Resource.find(resource.id).occupied
        end
      end
    end
  end

  test "under the query cache, a read after claim! sees the new occupied" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 5)
      Corvid::Resource.cache do
        assert_equal 0, Corvid::Resource.find(resource.id).occupied
        resource.claim!(3)
        assert_equal 3, Corvid::Resource.find(resource.id).occupied
      end
    end
  end

  test "under the query cache, an exhausted claim is re-decided after a release" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 1, occupied: 1)
      other = Corvid::Resource.find(resource.id)
      freeze_time do
        Corvid::Resource.cache do
          assert_raises(Corvid::Resource::CapacityExhausted) { resource.claim! }
          other.release!
          assert_equal true, resource.claim!
          assert_equal 1, db_occupied(resource.id)
        end
      end
    end
  end

  test "under the query cache, a row deleted after an exhausted claim is reported not found" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 1, occupied: 1)
      freeze_time do
        Corvid::Resource.cache do
          assert_raises(Corvid::Resource::CapacityExhausted) { resource.claim! }
          Corvid::Resource.where(id: resource.id).delete_all
          assert_raises(ActiveRecord::RecordNotFound) { resource.claim! }
        end
      end
    end
  end
end
