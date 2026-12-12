# frozen_string_literal: true

require "test_helper"

# corvid#434: tenant write guards on ConceptMap and ConceptMapElement
# beyond the spec cases, including the database's composite foreign key
# checked without the model in the way.
class Corvid::ConceptMapTenantWritesTest < ActiveSupport::TestCase
  TENANT = "tnt_434_guard"
  OTHER_TENANT = "tnt_434_guard_other"

  LOCAL_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-local"
  STD_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-standard"
  MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-guard"

  TenantWriteError = Corvid::ConceptMap::TenantWriteError

  def record_map(url)
    Corvid::ConceptMap.create!(url: url, status: "active", source_system: LOCAL_SYSTEM, target_system: STD_SYSTEM)
  end

  def record_element(map, source_code)
    Corvid::ConceptMapElement.create!(
      concept_map: map, source_code: source_code, target_code: "STD-1", equivalence: "equal"
    )
  end

  def map_row(url, overrides = {})
    { url: url, status: "active", source_system: LOCAL_SYSTEM, target_system: STD_SYSTEM }.merge(overrides)
  end

  def element_row(map, source_code, overrides = {})
    { concept_map_id: map.id, source_code: source_code, target_code: "STD-1", equivalence: "equal" }.merge(overrides)
  end

  def other_map
    @other_map ||= with_tenant(OTHER_TENANT) { record_map("#{MAP_URL}/other") }
  end

  def quoted(value)
    ActiveRecord::Base.connection.quote(value)
  end

  test "the composite foreign key rejects a raw SQL element whose tenant differs from its map" do
    map = with_tenant(TENANT) { record_map("#{MAP_URL}/raw-sql") }
    sql = <<~SQL.squish
      INSERT INTO corvid_concept_map_elements
        (tenant_identifier, concept_map_id, source_code, target_code, equivalence, created_at, updated_at)
      VALUES (#{quoted(OTHER_TENANT)}, #{map.id}, 'LOC-RAW-SQL', 'STD-1', 'equal', now(), now())
    SQL
    assert_raises(ActiveRecord::InvalidForeignKey) do
      ActiveRecord::Base.transaction(requires_new: true) { ActiveRecord::Base.connection.execute(sql) }
    end
  end

  test "a map's tenant cannot change in the database while it has elements" do
    map = with_tenant(TENANT) { record_map("#{MAP_URL}/pinned").tap { |m| record_element(m, "LOC-PIN") } }
    sql = "UPDATE corvid_concept_maps SET tenant_identifier = #{quoted(OTHER_TENANT)} WHERE id = #{map.id}"
    assert_raises(ActiveRecord::InvalidForeignKey) do
      ActiveRecord::Base.transaction(requires_new: true) { ActiveRecord::Base.connection.execute(sql) }
    end
  end

  test "bulk writes without tenant context raise MissingTenantContextError" do
    Corvid::TenantContext.reset!
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ConceptMap.unscoped.insert_all([ map_row("#{MAP_URL}/no-ctx", tenant_identifier: TENANT) ])
    end
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ConceptMap.unscoped.update_all(name: "Synthetic")
    end
  end

  test "insert, insert! and upsert with another tenant are refused" do
    with_tenant(TENANT) do
      row = map_row("#{MAP_URL}/single", tenant_identifier: OTHER_TENANT)
      assert_raises(TenantWriteError) { Corvid::ConceptMap.insert(row) }
      assert_raises(TenantWriteError) { Corvid::ConceptMap.insert!(row) }
      assert_raises(TenantWriteError) { Corvid::ConceptMap.upsert(row, unique_by: :idx_corvid_concept_maps_tenant_url_version) }
      assert_raises(TenantWriteError) { Corvid::ConceptMap.unscoped.insert_all!([ row ]) }
    end
    with_tenant(OTHER_TENANT) { assert_nil Corvid::ConceptMap.find_by(url: "#{MAP_URL}/single") }
  end

  test "a relation scoped to another tenant cannot insert into it" do
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMap.unscoped.where(tenant_identifier: OTHER_TENANT).insert_all([ map_row("#{MAP_URL}/scoped-other") ])
      end
    end
    with_tenant(OTHER_TENANT) { assert_nil Corvid::ConceptMap.find_by(url: "#{MAP_URL}/scoped-other") }
  end

  test "upsert rows may not name the primary key" do
    map = other_map
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMap.upsert_all([ map_row("#{MAP_URL}/hijack", id: map.id, tenant_identifier: TENANT) ])
      end
    end
    with_tenant(OTHER_TENANT) { assert_equal "#{MAP_URL}/other", map.reload.url }
  end

  test "bulk insert and update_all inside the current tenant still work" do
    with_tenant(TENANT) do
      Corvid::ConceptMap.insert_all([ map_row("#{MAP_URL}/bulk-ok") ])
      map = Corvid::ConceptMap.find_by!(url: "#{MAP_URL}/bulk-ok")
      assert_equal TENANT, map.tenant_identifier

      assert_equal 1, Corvid::ConceptMap.where(id: map.id).update_all(name: "Synthetic bulk")
      assert_equal "Synthetic bulk", map.reload.name

      map.elements.insert_all([ element_row(map, "LOC-BULK").except(:concept_map_id) ])
      assert_equal [ TENANT ], map.elements.pluck(:tenant_identifier)
      assert_equal 1, map.elements.update_all(comment: "Synthetic note")
    end
  end

  test "update_all is refused when the relation is not limited to the current tenant" do
    map = other_map
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) { Corvid::ConceptMap.unscoped.update_all(name: "Synthetic cross") }
      assert_raises(TenantWriteError) { Corvid::ConceptMap.update_all("tenant_identifier = 'x'") }
    end
    with_tenant(OTHER_TENANT) { assert_nil map.reload.name }
  end

  test "update_all of an element tenant is refused" do
    with_tenant(TENANT) do
      map = record_map("#{MAP_URL}/el-tenant")
      element = record_element(map, "LOC-EL-TENANT")
      assert_raises(TenantWriteError) { Corvid::ConceptMapElement.update_all(tenant_identifier: OTHER_TENANT) }
      assert_equal TENANT, element.reload.tenant_identifier
    end
  end

  test "element bulk insert into another tenant's map is refused even with the current tenant" do
    map = other_map
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMapElement.insert_all([ element_row(map, "LOC-FOREIGN-MAP") ])
      end
    end
    with_tenant(OTHER_TENANT) { assert_nil Corvid::ConceptMapElement.find_by(source_code: "LOC-FOREIGN-MAP") }
  end

  test "element upsert cannot update another tenant's conflicting element" do
    map = other_map
    element = with_tenant(OTHER_TENANT) { record_element(map, "LOC-CONFLICT") }
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMapElement.upsert_all(
          [ element_row(map, "LOC-CONFLICT", comment: "Synthetic takeover") ],
          unique_by: :idx_corvid_concept_map_elements_map_codes,
          update_only: [ :comment ]
        )
      end
    end
    with_tenant(OTHER_TENANT) { assert_nil element.reload.comment }
  end

  test "a foreign-tenant element row that ON CONFLICT would skip is still refused" do
    with_tenant(TENANT) do
      map = record_map("#{MAP_URL}/skip")
      element = record_element(map, "LOC-SKIP")
      # The row conflicts with an existing element, so ON CONFLICT DO
      # NOTHING skips it before the foreign key is checked.
      assert_raises(TenantWriteError) do
        Corvid::ConceptMapElement.insert_all([ element_row(map, "LOC-SKIP", tenant_identifier: OTHER_TENANT) ])
      end
      assert_equal TENANT, element.reload.tenant_identifier
    end
  end

  test "update_column of an element's map to another tenant's map is refused" do
    map = other_map
    with_tenant(TENANT) do
      home = record_map("#{MAP_URL}/home")
      element = record_element(home, "LOC-MOVE")
      assert_raises(TenantWriteError) { element.update_column(:concept_map_id, map.id) }
      assert_equal home.id, element.reload.concept_map_id
    end
  end

  test "save under no context is refused for a persisted map" do
    map = with_tenant(TENANT) { record_map("#{MAP_URL}/persisted") }
    Corvid::TenantContext.reset!
    map.name = "Synthetic no context"
    assert_raises(Corvid::MissingTenantContextError) { map.save(validate: false) }
    with_tenant(TENANT) { assert_nil map.reload.name }
  end

  test "destroy within the tenant removes the map and its elements" do
    with_tenant(TENANT) do
      map = record_map("#{MAP_URL}/destroy")
      record_element(map, "LOC-DESTROY")
      map.destroy!
      assert_nil Corvid::ConceptMap.find_by(id: map.id)
      assert_nil Corvid::ConceptMapElement.find_by(source_code: "LOC-DESTROY")
    end
  end
end
