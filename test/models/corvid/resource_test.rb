# frozen_string_literal: true

require "test_helper"

# corvid#334 (first slice): a tenant-scoped resource inventory row with a
# capacity and an occupied count. claim!/release! move occupied atomically and
# decide from the database row, never from a stale in-memory copy. Absence of a
# tenant context, or a row from another tenant, fails closed.
class Corvid::ResourceTest < ActiveSupport::TestCase
  TENANT = "tnt_334"
  OTHER_TENANT = "tnt_334_other"
  FACILITY = "fac_334"

  setup do
    Corvid::ResourceTypeRegistry.reset!
  end

  teardown do
    Corvid::ResourceTypeRegistry.reset!
  end

  def create_resource(identifier: "res_334_a", resource_type: "treatment_bed", capacity: 3, occupied: 0, **extra)
    Corvid::Resource.create!(
      { facility_identifier: FACILITY, resource_identifier: identifier, resource_type: resource_type,
        capacity: capacity, occupied: occupied }.merge(extra)
    )
  end

  def build_resource(**overrides)
    Corvid::Resource.new(
      { facility_identifier: FACILITY, resource_identifier: "res_334_a", resource_type: "treatment_bed",
        capacity: 3, occupied: 0 }.merge(overrides)
    )
  end

  def db_occupied(id)
    Corvid::Resource.unscoped.where(id: id).pick(:occupied)
  end

  def db_capacity(id)
    Corvid::Resource.unscoped.where(id: id).pick(:capacity)
  end

  # Runs a statement expected to fail at the database inside a savepoint so the
  # surrounding test transaction stays usable.
  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(overrides = {})
    { tenant_identifier: TENANT, facility_identifier: FACILITY, resource_identifier: "res_334_raw",
      resource_type: "treatment_bed", capacity: 2, occupied: 0 }.merge(overrides)
  end

  # -- schema ---------------------------------------------------------------

  test "table is corvid_resources with the pinned columns" do
    assert_equal "corvid_resources", Corvid::Resource.table_name
    expected = %w[id tenant_identifier facility_identifier resource_identifier resource_type
                  capacity occupied created_at updated_at]
    assert_equal expected.sort, Corvid::Resource.column_names.sort
  end

  test "column nullability, types and occupied default" do
    cols = Corvid::Resource.columns_hash
    %w[tenant_identifier resource_identifier resource_type capacity occupied].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    assert_equal true, cols.fetch("facility_identifier").null, "facility_identifier should be nullable"
    assert_equal :integer, cols.fetch("capacity").type
    assert_equal :integer, cols.fetch("occupied").type
    assert_equal :string, cols.fetch("resource_identifier").type
    assert_equal :string, cols.fetch("resource_type").type
    assert_equal "0", cols.fetch("occupied").default.to_s
  end

  test "exception classes are StandardError subclasses" do
    assert Corvid::Resource::CapacityExhausted < StandardError
    assert Corvid::Resource::ReleaseExceedsOccupancy < StandardError
  end

  # -- creation and validations --------------------------------------------

  test "creates a resource in the current tenant with occupied defaulting to 0" do
    with_tenant(TENANT) do
      resource = Corvid::Resource.create!(
        facility_identifier: FACILITY, resource_identifier: "res_334_a", resource_type: "housing_unit", capacity: 4
      )
      resource.reload
      assert_equal TENANT, resource.tenant_identifier
      assert_equal 0, resource.occupied
      assert_equal 4, resource.capacity
      assert_equal 4, resource.available
    end
  end

  test "facility_identifier is optional" do
    with_tenant(TENANT) do
      assert build_resource(facility_identifier: nil).save
    end
  end

  test "every built-in resource type is accepted" do
    with_tenant(TENANT) do
      %w[housing_unit treatment_bed in_home_support_slot].each_with_index do |type, i|
        assert build_resource(resource_identifier: "res_334_#{i}", resource_type: type).save, "#{type} refused"
      end
    end
  end

  test "unknown, nil and blank resource types are refused and nothing is saved" do
    with_tenant(TENANT) do
      [ "not_a_type_334", nil, "", "   " ].each do |bad|
        resource = build_resource(resource_type: bad)
        refute resource.save, "resource_type #{bad.inspect} should be refused"
        assert resource.errors[:resource_type].any?
      end
      assert_equal 0, Corvid::Resource.count
    end
  end

  test "resource_type is checked against the registry at validation time" do
    with_tenant(TENANT) do
      Corvid::ResourceTypeRegistry.register("respite_slot_334", display_name: "Respite slot")
      resource = build_resource(resource_type: "respite_slot_334")
      assert resource.valid?

      Corvid::ResourceTypeRegistry.reset!
      refute resource.valid?
      assert resource.errors[:resource_type].any?
    end
  end

  test "blank or whitespace resource_identifier is refused and nothing is saved" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        resource = build_resource(resource_identifier: blank)
        refute resource.save, "resource_identifier #{blank.inspect} should be refused"
        assert resource.errors[:resource_identifier].any?
      end
      assert_equal 0, Corvid::Resource.count
    end
  end

  test "capacity must be an integer >= 0" do
    with_tenant(TENANT) do
      [ nil, -1, 1.5, "abc" ].each do |bad|
        resource = build_resource(capacity: bad)
        refute resource.save, "capacity #{bad.inspect} should be refused"
        assert resource.errors[:capacity].any?
      end
      assert_equal 0, Corvid::Resource.count

      assert build_resource(capacity: 0).save, "capacity 0 should be accepted"
    end
  end

  test "occupied must be an integer between 0 and capacity" do
    with_tenant(TENANT) do
      [ nil, -1, 1.5, "abc", 4 ].each do |bad|
        resource = build_resource(capacity: 3, occupied: bad)
        refute resource.save, "occupied #{bad.inspect} should be refused"
        assert resource.errors[:occupied].any? || resource.errors[:capacity].any?
      end
      assert_equal 0, Corvid::Resource.count

      assert build_resource(capacity: 3, occupied: 3).save, "occupied == capacity should be accepted"
    end
  end

  test "resource_identifier is unique within a tenant" do
    with_tenant(TENANT) do
      create_resource(identifier: "res_334_dup")
      dup = build_resource(resource_identifier: "res_334_dup")
      refute dup.save
      assert dup.errors[:resource_identifier].any?
      assert_equal 1, Corvid::Resource.count
    end
  end

  test "the same resource_identifier in another tenant is fine" do
    with_tenant(TENANT) { create_resource(identifier: "res_334_shared") }
    with_tenant(OTHER_TENANT) do
      assert build_resource(resource_identifier: "res_334_shared").save
    end
    assert_equal 2, Corvid::Resource.unscoped.where(resource_identifier: "res_334_shared").count
  end

  test "reducing capacity below occupied on an existing record is invalid and not saved" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 3, occupied: 2)
      resource.capacity = 1
      refute resource.save
      assert resource.errors[:capacity].any? || resource.errors[:occupied].any?
      assert_equal 3, db_capacity(resource.id)

      resource.capacity = 2
      assert resource.save, "capacity == occupied should be accepted"
      assert_equal 2, db_capacity(resource.id)
    end
  end

  # -- database constraints -------------------------------------------------

  test "database refuses negative capacity" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::Resource.insert_all!([ raw_row(capacity: -1) ]) }
    end
  end

  test "database refuses negative occupied" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::Resource.insert_all!([ raw_row(occupied: -1) ]) }
    end
  end

  test "database refuses occupied greater than capacity on insert and update" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::Resource.insert_all!([ raw_row(capacity: 2, occupied: 3) ]) }

      resource = create_resource(capacity: 2, occupied: 1)
      assert_db_rejects { Corvid::Resource.where(id: resource.id).update_all(occupied: 3) }
      assert_db_rejects { Corvid::Resource.where(id: resource.id).update_all(capacity: 0) }
      assert_equal 1, db_occupied(resource.id)
      assert_equal 2, db_capacity(resource.id)
    end
  end

  test "database refuses a blank resource_identifier" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::Resource.insert_all!([ raw_row(resource_identifier: "") ]) }
      assert_db_rejects { Corvid::Resource.insert_all!([ raw_row(resource_identifier: "   ") ]) }
    end
  end

  test "database refuses a duplicate tenant and resource_identifier" do
    with_tenant(TENANT) do
      Corvid::Resource.insert_all!([ raw_row(resource_identifier: "res_334_dup") ])
      assert_db_rejects { Corvid::Resource.insert_all!([ raw_row(resource_identifier: "res_334_dup") ]) }
    end
    with_tenant(OTHER_TENANT) do
      Corvid::Resource.insert_all!([ raw_row(tenant_identifier: OTHER_TENANT, resource_identifier: "res_334_dup") ])
    end
    assert_equal 2, Corvid::Resource.unscoped.where(resource_identifier: "res_334_dup").count
  end

  # -- tenant reads ---------------------------------------------------------

  test "reads under tenant A never return tenant B rows" do
    a = with_tenant(TENANT) { create_resource(identifier: "res_334_a") }
    b = with_tenant(OTHER_TENANT) { create_resource(identifier: "res_334_b") }

    with_tenant(TENANT) do
      assert_equal [ a.id ], Corvid::Resource.all.map(&:id)
      assert_raises(ActiveRecord::RecordNotFound) { Corvid::Resource.find(b.id) }
    end
    with_tenant(OTHER_TENANT) do
      assert_equal [ b.id ], Corvid::Resource.all.map(&:id)
    end
  end

  test "reads without a tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::Resource.all.to_a }
  end

  # -- available ------------------------------------------------------------

  test "available is capacity minus occupied" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 5, occupied: 2)
      assert_equal 3, resource.available
      assert_kind_of Integer, resource.available
    end
  end

  # -- claim! ---------------------------------------------------------------

  test "claim! takes one unit by default and returns true" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 3, occupied: 0)
      assert_equal true, resource.claim!
      assert_equal 1, resource.occupied
      assert_equal 2, resource.available
      assert_equal 1, db_occupied(resource.id)
    end
  end

  test "claim! takes the requested number of units" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 5, occupied: 1)
      assert_equal true, resource.claim!(3)
      assert_equal 4, resource.occupied
      assert_equal 4, db_occupied(resource.id)
    end
  end

  test "claim! up to exactly capacity succeeds" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 2, occupied: 0)
      assert_equal true, resource.claim!(2)
      assert_equal 0, resource.available
      assert_equal 2, db_occupied(resource.id)
    end
  end

  test "claim! beyond available raises CapacityExhausted and nothing changes" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 3, occupied: 2)
      assert_raises(Corvid::Resource::CapacityExhausted) { resource.claim!(2) }
      assert_equal 2, db_occupied(resource.id)

      full = create_resource(identifier: "res_334_full", capacity: 1, occupied: 1)
      assert_raises(Corvid::Resource::CapacityExhausted) { full.claim! }
      assert_equal 1, db_occupied(full.id)
    end
  end

  test "claim! on a zero-capacity resource raises CapacityExhausted" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 0, occupied: 0)
      assert_raises(Corvid::Resource::CapacityExhausted) { resource.claim! }
      assert_equal 0, db_occupied(resource.id)
    end
  end

  test "claim! refuses non-positive or non-integer units and nothing changes" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 5, occupied: 1)
      [ 0, -1, 1.0, "1", nil ].each do |bad|
        assert_raises(ArgumentError, "units #{bad.inspect} should be refused") { resource.claim!(bad) }
      end
      assert_equal 1, db_occupied(resource.id)
    end
  end

  test "claim! on an unsaved record raises ArgumentError" do
    with_tenant(TENANT) do
      resource = build_resource(capacity: 3)
      assert_raises(ArgumentError) { resource.claim! }
      assert_equal 0, Corvid::Resource.count
    end
  end

  test "claim! decides from the database, not a stale in-memory copy" do
    with_tenant(TENANT) do
      created = create_resource(capacity: 1, occupied: 0)
      first = Corvid::Resource.find(created.id)
      stale = Corvid::Resource.find(created.id)

      assert_equal true, first.claim!
      assert_equal 1, stale.available, "precondition: the stale copy still believes a unit is free"
      assert_raises(Corvid::Resource::CapacityExhausted) { stale.claim! }
      assert_equal 1, db_occupied(created.id)
    end
  end

  test "a successful claim! through a stale copy shows the database's new occupied" do
    with_tenant(TENANT) do
      created = create_resource(capacity: 3, occupied: 0)
      first = Corvid::Resource.find(created.id)
      stale = Corvid::Resource.find(created.id)

      first.claim!
      assert_equal true, stale.claim!
      assert_equal 2, stale.occupied
      assert_equal 2, db_occupied(created.id)
    end
  end

  test "claim! on tenant A's row under tenant B raises RecordNotFound and A is unchanged" do
    created = with_tenant(TENANT) { create_resource(capacity: 3, occupied: 1) }

    with_tenant(OTHER_TENANT) do
      foreign = Corvid::Resource.unscoped.find(created.id)
      assert_raises(ActiveRecord::RecordNotFound) { foreign.claim! }
    end
    assert_equal 1, db_occupied(created.id)
  end

  test "claim! without a tenant context raises MissingTenantContextError and nothing changes" do
    created = with_tenant(TENANT) { create_resource(capacity: 3, occupied: 1) }
    loaded = Corvid::Resource.unscoped.find(created.id)

    assert_raises(Corvid::MissingTenantContextError) { loaded.claim! }
    assert_equal 1, db_occupied(created.id)
  end

  # -- release! -------------------------------------------------------------

  test "release! returns one unit by default and returns true" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 3, occupied: 2)
      assert_equal true, resource.release!
      assert_equal 1, resource.occupied
      assert_equal 1, db_occupied(resource.id)
    end
  end

  test "release! returns the requested number of units" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 5, occupied: 4)
      assert_equal true, resource.release!(4)
      assert_equal 0, resource.occupied
      assert_equal 0, db_occupied(resource.id)
    end
  end

  test "release! beyond occupied raises ReleaseExceedsOccupancy and nothing changes" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 5, occupied: 1)
      assert_raises(Corvid::Resource::ReleaseExceedsOccupancy) { resource.release!(2) }
      assert_equal 1, db_occupied(resource.id)

      empty = create_resource(identifier: "res_334_empty", capacity: 5, occupied: 0)
      assert_raises(Corvid::Resource::ReleaseExceedsOccupancy) { empty.release! }
      assert_equal 0, db_occupied(empty.id)
    end
  end

  test "release! refuses non-positive or non-integer units and nothing changes" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 5, occupied: 3)
      [ 0, -1, 1.0, "1", nil ].each do |bad|
        assert_raises(ArgumentError, "units #{bad.inspect} should be refused") { resource.release!(bad) }
      end
      assert_equal 3, db_occupied(resource.id)
    end
  end

  test "release! on an unsaved record raises ArgumentError" do
    with_tenant(TENANT) do
      resource = build_resource(capacity: 3, occupied: 1)
      assert_raises(ArgumentError) { resource.release! }
      assert_equal 0, Corvid::Resource.count
    end
  end

  test "release! decides from the database, not a stale in-memory copy" do
    with_tenant(TENANT) do
      created = create_resource(capacity: 3, occupied: 1)
      first = Corvid::Resource.find(created.id)
      stale = Corvid::Resource.find(created.id)

      assert_equal true, first.release!
      assert_raises(Corvid::Resource::ReleaseExceedsOccupancy) { stale.release! }
      assert_equal 0, db_occupied(created.id)
    end
  end

  test "release! on tenant A's row under tenant B raises RecordNotFound and A is unchanged" do
    created = with_tenant(TENANT) { create_resource(capacity: 3, occupied: 2) }

    with_tenant(OTHER_TENANT) do
      foreign = Corvid::Resource.unscoped.find(created.id)
      assert_raises(ActiveRecord::RecordNotFound) { foreign.release! }
    end
    assert_equal 2, db_occupied(created.id)
  end

  test "release! without a tenant context raises MissingTenantContextError and nothing changes" do
    created = with_tenant(TENANT) { create_resource(capacity: 3, occupied: 2) }
    loaded = Corvid::Resource.unscoped.find(created.id)

    assert_raises(Corvid::MissingTenantContextError) { loaded.release! }
    assert_equal 2, db_occupied(created.id)
  end
end
