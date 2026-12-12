# frozen_string_literal: true

require "test_helper"

# corvid#434 round 2: edge cases of the tenant write guards that the
# spec tests do not pin.
class Corvid::ConceptMapTenantWritesEdgesTest < ActiveSupport::TestCase
  TENANT = "tnt_434_edge"
  OTHER_TENANT = "tnt_434_edge_other"

  LOCAL_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-local"
  STD_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-standard"
  MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-edge"
  MAP_UNIQUE_INDEX = :idx_corvid_concept_maps_tenant_url_version

  TenantWriteError = Corvid::ConceptMap::TenantWriteError

  def record_map(url)
    Corvid::ConceptMap.create!(url: url, status: "active", source_system: LOCAL_SYSTEM, target_system: STD_SYSTEM)
  end

  def map_row(url, overrides = {})
    { url: url, status: "active", source_system: LOCAL_SYSTEM, target_system: STD_SYSTEM }.merge(overrides)
  end

  test "destroy, destroy! and delete of a row another session already removed are refused" do
    with_tenant(TENANT) do
      %i[destroy destroy! delete].each do |removal|
        map = record_map("#{MAP_URL}/gone-#{removal}")
        Corvid::ConceptMap.unscoped.where(id: map.id).delete_all
        assert_raises(TenantWriteError, removal.to_s) { map.public_send(removal) }
        assert_not map.destroyed?, "#{removal} must not mark a refused row destroyed"
      end
    end
  end

  test "save of a row another session already removed is refused and recreates nothing" do
    with_tenant(TENANT) do
      map = record_map("#{MAP_URL}/gone-save")
      Corvid::ConceptMap.unscoped.where(id: map.id).delete_all
      map.name = "Synthetic gone"
      assert_raises(TenantWriteError) { map.save(validate: false) }
      assert_raises(TenantWriteError) { map.update_columns(name: "Synthetic gone") }
      assert_equal 0, Corvid::ConceptMap.unscoped.where(id: map.id).count
    end
  end

  test "a String on_duplicate that names a permitted Symbol is still refused" do
    with_tenant(TENANT) do
      map = record_map("#{MAP_URL}/dup-string-update")
      assert_raises(TenantWriteError) do
        Corvid::ConceptMap.upsert_all(
          [ map_row(map.url, version: nil, name: "Synthetic") ],
          unique_by: MAP_UNIQUE_INDEX,
          on_duplicate: "update"
        )
      end
      assert_nil Corvid::ConceptMap.unscoped.find(map.id).name
    end
  end

  test "an in-tenant upsert with on_duplicate :skip leaves the existing row" do
    with_tenant(TENANT) do
      map = record_map("#{MAP_URL}/dup-skip")
      Corvid::ConceptMap.upsert_all(
        [ map_row(map.url, version: nil, name: "Synthetic") ],
        unique_by: MAP_UNIQUE_INDEX,
        on_duplicate: :skip
      )
      assert_nil Corvid::ConceptMap.unscoped.find(map.id).name
    end
  end

  test "a subclass of ConceptMapElement keeps the bulk insert guard" do
    foreign = with_tenant(OTHER_TENANT) { record_map("#{MAP_URL}/sub-foreign") }
    subclass = Class.new(Corvid::ConceptMapElement) { def self.name = "Corvid::ConceptMapElement" }
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        subclass.insert_all(
          [ { concept_map_id: foreign.id, source_code: "LOC-SUB", target_code: "STD-1", equivalence: "equal" } ]
        )
      end
    end
    assert_equal 0, Corvid::ConceptMapElement.unscoped.where(source_code: "LOC-SUB").count
  end
end
