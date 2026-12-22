# frozen_string_literal: true

require "test_helper"

# corvid#334 (first slice): edge cases for claim!/release! beyond the spec
# file. Each case must fail closed and leave the row unchanged.
class Corvid::ResourceEdgeTest < ActiveSupport::TestCase
  TENANT = "tnt_334_edge"

  setup { Corvid::ResourceTypeRegistry.reset! }
  teardown { Corvid::ResourceTypeRegistry.reset! }

  def create_resource(capacity: 3, occupied: 1)
    Corvid::Resource.create!(resource_identifier: "res_334_edge_#{SecureRandom.hex(3)}",
                             resource_type: "housing_unit", capacity: capacity, occupied: occupied)
  end

  def db_occupied(id)
    Corvid::Resource.unscoped.where(id: id).pick(:occupied)
  end

  test "boolean units are refused" do
    with_tenant(TENANT) do
      resource = create_resource
      [ true, false ].each do |bad|
        assert_raises(ArgumentError) { resource.claim!(bad) }
        assert_raises(ArgumentError) { resource.release!(bad) }
      end
      assert_equal 1, db_occupied(resource.id)
    end
  end

  test "units beyond the integer column range are refused as arguments" do
    with_tenant(TENANT) do
      resource = create_resource
      [ Corvid::Resource::MAX_UNITS + 1, 2**64 ].each do |bad|
        assert_raises(ArgumentError) { resource.claim!(bad) }
        assert_raises(ArgumentError) { resource.release!(bad) }
      end
      assert_equal 1, db_occupied(resource.id)
    end
  end

  test "the largest allowed claim does not overflow occupied + units in the database" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 5, occupied: 1)
      assert_raises(Corvid::Resource::CapacityExhausted) { resource.claim!(Corvid::Resource::MAX_UNITS) }
      assert_raises(Corvid::Resource::ReleaseExceedsOccupancy) { resource.release!(Corvid::Resource::MAX_UNITS) }
      assert_equal 1, db_occupied(resource.id)
    end
  end

  test "a row deleted after loading raises RecordNotFound, not CapacityExhausted" do
    with_tenant(TENANT) do
      resource = create_resource
      Corvid::Resource.where(id: resource.id).delete_all
      assert_raises(ActiveRecord::RecordNotFound) { resource.claim! }
      assert_raises(ActiveRecord::RecordNotFound) { resource.release! }
    end
  end

  test "a row moved to another tenant after loading raises RecordNotFound and is unchanged" do
    with_tenant(TENANT) do
      resource = create_resource
      Corvid::Resource.unscoped.where(id: resource.id).update_all(tenant_identifier: "tnt_334_edge_moved")
      assert_raises(ActiveRecord::RecordNotFound) { resource.claim! }
      assert_equal 1, db_occupied(resource.id)
    end
  end

  test "an exhausted claim leaves the in-memory record and updated_at untouched" do
    with_tenant(TENANT) do
      resource = create_resource(capacity: 1, occupied: 1)
      before = Corvid::Resource.unscoped.where(id: resource.id).pick(:updated_at)
      assert_raises(Corvid::Resource::CapacityExhausted) { resource.claim! }
      assert_equal 1, resource.occupied
      assert_equal before, Corvid::Resource.unscoped.where(id: resource.id).pick(:updated_at)
    end
  end
end
