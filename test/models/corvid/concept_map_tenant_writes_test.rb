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

  # --- corvid#434 round 2: reproduced gaps in the tenant write guards ---

  MAP_UNIQUE_INDEX = :idx_corvid_concept_maps_tenant_url_version
  ELEMENT_UNIQUE_INDEX = :idx_corvid_concept_map_elements_map_codes

  def stored_map(id)
    Corvid::ConceptMap.unscoped.find_by(id: id)
  end

  def stored_element(id)
    Corvid::ConceptMapElement.unscoped.find_by(id: id)
  end

  def other_element(source_code = "LOC-OTHER")
    map = other_map
    with_tenant(OTHER_TENANT) { record_element(map, source_code) }
  end

  def assert_map_untouched(map, tenant)
    row = stored_map(map.id)
    assert_not_nil row, "the map row must still be present"
    assert_equal tenant, row.tenant_identifier
    assert_nil row.name
    assert_equal map.url, row.url
  end

  def assert_element_untouched(element, tenant, map)
    row = stored_element(element.id)
    assert_not_nil row, "the element row must still be present"
    assert_equal tenant, row.tenant_identifier
    assert_equal map.id, row.concept_map_id
    assert_nil row.comment
  end

  # Loads another tenant's row and makes dirty tracking believe it is
  # stored under the current tenant.
  def forged(record, tenant)
    row = record.class.unscoped.find(record.id)
    row.tenant_identifier = tenant
    row.clear_changes_information
    row
  end

  test "map upsert with an Arel on_duplicate that reassigns the tenant is refused" do
    other_map
    map = with_tenant(TENANT) { record_map("#{MAP_URL}/dup-arel") }
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMap.upsert_all(
          [ map_row(map.url, version: nil) ],
          unique_by: MAP_UNIQUE_INDEX,
          on_duplicate: Arel.sql("tenant_identifier = #{quoted(OTHER_TENANT)}")
        )
      end
    end
    assert_map_untouched(map, TENANT)
  end

  test "map upsert with a plain String on_duplicate is refused" do
    map = with_tenant(TENANT) { record_map("#{MAP_URL}/dup-string") }
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMap.upsert_all(
          [ map_row(map.url, version: nil) ],
          unique_by: MAP_UNIQUE_INDEX,
          on_duplicate: "tenant_identifier = #{quoted(OTHER_TENANT)}"
        )
      end
    end
    assert_map_untouched(map, TENANT)
  end

  test "map upsert with an Arel on_duplicate that only sets a harmless column is still refused" do
    map = with_tenant(TENANT) { record_map("#{MAP_URL}/dup-arel-name") }
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMap.upsert_all(
          [ map_row(map.url, version: nil) ],
          unique_by: MAP_UNIQUE_INDEX,
          on_duplicate: Arel.sql("name = 'Synthetic raw'")
        )
      end
    end
    assert_map_untouched(map, TENANT)
  end

  test "element upsert with an Arel on_duplicate that moves the element to another tenant's map is refused" do
    foreign = other_map
    map, element = with_tenant(TENANT) do
      m = record_map("#{MAP_URL}/el-dup-arel")
      [ m, record_element(m, "LOC-1") ]
    end
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMapElement.upsert_all(
          [ element_row(map, "LOC-1") ],
          unique_by: ELEMENT_UNIQUE_INDEX,
          on_duplicate: Arel.sql("tenant_identifier = #{quoted(OTHER_TENANT)}, concept_map_id = #{foreign.id.to_i}")
        )
      end
    end
    assert_element_untouched(element, TENANT, map)
  end

  test "element upsert with a plain String on_duplicate is refused" do
    foreign = other_map
    map, element = with_tenant(TENANT) do
      m = record_map("#{MAP_URL}/el-dup-string")
      [ m, record_element(m, "LOC-1") ]
    end
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMapElement.upsert_all(
          [ element_row(map, "LOC-1") ],
          unique_by: ELEMENT_UNIQUE_INDEX,
          on_duplicate: "tenant_identifier = #{quoted(OTHER_TENANT)}, concept_map_id = #{foreign.id.to_i}"
        )
      end
    end
    assert_element_untouched(element, TENANT, map)
  end

  test "map upsert with update_only naming tenant_identifier is refused" do
    map = with_tenant(TENANT) { record_map("#{MAP_URL}/only-tenant") }
    with_tenant(TENANT) do
      [ [ :tenant_identifier ], [ "tenant_identifier" ], [ :name, :tenant_identifier ], :tenant_identifier ].each do |columns|
        assert_raises(TenantWriteError, "update_only: #{columns.inspect}") do
          Corvid::ConceptMap.upsert_all(
            [ map_row(map.url, version: nil, name: "Synthetic locked") ],
            unique_by: MAP_UNIQUE_INDEX,
            update_only: columns
          )
        end
      end
    end
    assert_map_untouched(map, TENANT)
  end

  test "element upsert with update_only naming tenant_identifier or concept_map_id is refused" do
    map, element = with_tenant(TENANT) do
      m = record_map("#{MAP_URL}/el-only")
      [ m, record_element(m, "LOC-1") ]
    end
    with_tenant(TENANT) do
      [ [ :tenant_identifier ], [ :concept_map_id ], [ "concept_map_id" ], [ :comment, :concept_map_id ] ].each do |columns|
        assert_raises(TenantWriteError, "update_only: #{columns.inspect}") do
          Corvid::ConceptMapElement.upsert_all(
            [ element_row(map, "LOC-1", comment: "Synthetic locked") ],
            unique_by: ELEMENT_UNIQUE_INDEX,
            update_only: columns
          )
        end
      end
    end
    assert_element_untouched(element, TENANT, map)
  end

  test "an in-tenant map upsert with update_only name still updates the name" do
    with_tenant(TENANT) do
      map = record_map("#{MAP_URL}/only-name")
      Corvid::ConceptMap.upsert_all(
        [ map_row(map.url, version: nil, name: "Synthetic upsert") ],
        unique_by: MAP_UNIQUE_INDEX,
        update_only: [ :name ]
      )
      assert_equal 1, Corvid::ConceptMap.unscoped.where(url: map.url).count
      row = stored_map(map.id)
      assert_equal "Synthetic upsert", row.name
      assert_equal TENANT, row.tenant_identifier
    end
  end

  %i[destroy destroy! delete].each do |removal|
    test "#{removal} of another tenant's map loaded unscoped is refused" do
      map = other_map
      with_tenant(TENANT) do
        loaded = Corvid::ConceptMap.unscoped.find(map.id)
        assert_raises(TenantWriteError) { loaded.public_send(removal) }
      end
      assert_map_untouched(map, OTHER_TENANT)
    end

    test "#{removal} of another tenant's element loaded unscoped is refused" do
      element = other_element
      with_tenant(TENANT) do
        loaded = Corvid::ConceptMapElement.unscoped.find(element.id)
        assert_raises(TenantWriteError) { loaded.public_send(removal) }
      end
      assert_element_untouched(element, OTHER_TENANT, other_map)
    end
  end

  %i[destroy delete].each do |removal|
    test "#{removal} of a persisted map without tenant context raises MissingTenantContextError" do
      map = with_tenant(TENANT) { record_map("#{MAP_URL}/no-ctx-#{removal}") }
      Corvid::TenantContext.reset!
      loaded = Corvid::ConceptMap.unscoped.find(map.id)
      assert_raises(Corvid::MissingTenantContextError) { loaded.public_send(removal) }
      assert_map_untouched(map, TENANT)
    end

    test "#{removal} of a persisted element without tenant context raises MissingTenantContextError" do
      map, element = with_tenant(TENANT) do
        m = record_map("#{MAP_URL}/no-ctx-el-#{removal}")
        [ m, record_element(m, "LOC-NO-CTX") ]
      end
      Corvid::TenantContext.reset!
      loaded = Corvid::ConceptMapElement.unscoped.find(element.id)
      assert_raises(Corvid::MissingTenantContextError) { loaded.public_send(removal) }
      assert_element_untouched(element, TENANT, map)
    end
  end

  test "unscoped destroy_all of another tenant's map is refused" do
    map = other_map
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) { Corvid::ConceptMap.unscoped.where(id: map.id).destroy_all }
    end
    assert_map_untouched(map, OTHER_TENANT)
  end

  test "unscoped destroy_all of another tenant's element is refused" do
    element = other_element
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) { Corvid::ConceptMapElement.unscoped.where(id: element.id).destroy_all }
    end
    assert_element_untouched(element, OTHER_TENANT, other_map)
  end

  test "in-tenant destroy, delete and destroy_all still remove rows" do
    with_tenant(TENANT) do
      map = record_map("#{MAP_URL}/in-tenant-destroy")
      first = record_element(map, "LOC-D1")
      second = record_element(map, "LOC-D2")
      record_element(map, "LOC-D3")

      first.destroy!
      second.delete
      assert_nil stored_element(first.id)
      assert_nil stored_element(second.id)

      # The map goes, and dependent: :destroy takes its last element.
      assert_equal 1, Corvid::ConceptMap.where(id: map.id).destroy_all.size
      assert_nil stored_map(map.id)
      assert_equal 0, Corvid::ConceptMapElement.unscoped.where(concept_map_id: map.id).count

      lone = record_map("#{MAP_URL}/in-tenant-delete")
      lone.delete
      assert_nil stored_map(lone.id)
    end
  end

  test "save! after forging the loaded tenant of another tenant's map is refused" do
    map = other_map
    with_tenant(TENANT) do
      row = forged(map, TENANT)
      row.name = "x"
      assert_raises(TenantWriteError) { row.save! }
    end
    assert_map_untouched(map, OTHER_TENANT)
  end

  test "save without validation after forging the loaded tenant is refused" do
    map = other_map
    with_tenant(TENANT) do
      row = forged(map, TENANT)
      row.name = "x"
      assert_raises(TenantWriteError) { row.save(validate: false) }
    end
    assert_map_untouched(map, OTHER_TENANT)
  end

  test "update_columns after forging the loaded tenant of another tenant's map is refused" do
    map = other_map
    with_tenant(TENANT) do
      row = forged(map, TENANT)
      assert_raises(TenantWriteError) { row.update_columns(name: "x") }
    end
    assert_map_untouched(map, OTHER_TENANT)
  end

  test "touch after forging the loaded tenant of another tenant's map is refused" do
    map = other_map
    before = stored_map(map.id).updated_at
    with_tenant(TENANT) do
      row = forged(map, TENANT)
      travel(1.hour) { assert_raises(TenantWriteError) { row.touch } }
    end
    assert_map_untouched(map, OTHER_TENANT)
    assert_equal before, stored_map(map.id).updated_at
  end

  test "destroy after forging the loaded tenant of another tenant's map is refused" do
    map = other_map
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) { forged(map, TENANT).destroy }
    end
    assert_map_untouched(map, OTHER_TENANT)
  end

  test "save! and destroy after forging the loaded tenant of another tenant's element are refused" do
    element = other_element
    with_tenant(TENANT) do
      row = forged(element, TENANT)
      row.comment = "x"
      assert_raises(TenantWriteError) { row.save(validate: false) }
      assert_element_untouched(element, OTHER_TENANT, other_map)
      assert_raises(TenantWriteError) { forged(element, TENANT).update_columns(comment: "x") }
      assert_element_untouched(element, OTHER_TENANT, other_map)
      assert_raises(TenantWriteError) { forged(element, TENANT).destroy }
    end
    assert_element_untouched(element, OTHER_TENANT, other_map)
  end

  test "in-tenant element insert_all accepts the map id as a String" do
    with_tenant(TENANT) do
      map = record_map("#{MAP_URL}/string-id")
      Corvid::ConceptMapElement.insert_all(
        [ { concept_map_id: map.id.to_s, source_code: "LOC-STR", target_code: "STD-1", equivalence: "equal" } ]
      )
      rows = Corvid::ConceptMapElement.unscoped.where(source_code: "LOC-STR").to_a
      assert_equal 1, rows.size
      assert_equal map.id, rows.first.concept_map_id
      assert_equal TENANT, rows.first.tenant_identifier
    end
  end

  test "element insert_all with another tenant's map id as a String is still refused" do
    map = other_map
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        Corvid::ConceptMapElement.insert_all(
          [ { concept_map_id: map.id.to_s, source_code: "LOC-STR-FOREIGN", target_code: "STD-1", equivalence: "equal" } ]
        )
      end
    end
    assert_equal 0, Corvid::ConceptMapElement.unscoped.where(source_code: "LOC-STR-FOREIGN").count
  end

  def map_subclass
    Class.new(Corvid::ConceptMap) { def self.name = "Corvid::ConceptMap" }
  end

  def element_subclass
    Class.new(Corvid::ConceptMapElement) { def self.name = "Corvid::ConceptMapElement" }
  end

  test "a subclass of ConceptMap keeps the update_all guard" do
    map = other_map
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) { map_subclass.unscoped.where(id: map.id).update_all(name: "x") }
    end
    assert_map_untouched(map, OTHER_TENANT)
  end

  test "a subclass of ConceptMap keeps the bulk insert guard" do
    url = "#{MAP_URL}/subclass-insert"
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        map_subclass.unscoped.insert_all([ map_row(url, tenant_identifier: OTHER_TENANT) ])
      end
    end
    assert_equal 0, Corvid::ConceptMap.unscoped.where(url: url).count
  end

  test "a subclass of ConceptMapElement keeps the update_all guard" do
    element = other_element
    with_tenant(TENANT) do
      assert_raises(TenantWriteError) do
        element_subclass.unscoped.where(id: element.id).update_all(comment: "x")
      end
    end
    assert_element_untouched(element, OTHER_TENANT, other_map)
  end
end
