# frozen_string_literal: true

require "test_helper"

# corvid#434 (slice 1): tenant-scoped ConceptMap metadata for terminology translation.
class Corvid::ConceptMapTest < ActiveSupport::TestCase
  TENANT = "tnt_434"
  OTHER_TENANT = "tnt_434_other"

  LOCAL_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-local"
  STD_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-standard"
  MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-local-to-standard"

  def build_map(**attrs)
    Corvid::ConceptMap.new(
      {
        url: MAP_URL,
        status: "active",
        source_system: LOCAL_SYSTEM,
        target_system: STD_SYSTEM
      }.merge(attrs)
    )
  end

  def record_map(**attrs)
    build_map(**attrs).tap(&:save!)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: TENANT,
      url: MAP_URL,
      status: "active",
      source_system: LOCAL_SYSTEM,
      target_system: STD_SYSTEM
    }.merge(overrides)
  end

  # -- constants and schema -------------------------------------------------

  test "publication status codes are exactly FHIR publication-status values" do
    expected = %w[draft active retired unknown]
    assert_equal expected, Corvid::ConceptMap::STATUSES
  end

  test "table is corvid_concept_maps with the pinned columns" do
    assert_equal "corvid_concept_maps", Corvid::ConceptMap.table_name
    expected = %w[
      id tenant_identifier url version name status source_system target_system created_at updated_at
    ]
    assert_equal expected.sort, Corvid::ConceptMap.column_names.sort
  end

  test "required string columns are NOT NULL and version and name are nullable" do
    cols = Corvid::ConceptMap.columns_hash
    %w[tenant_identifier url status source_system target_system].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[version name].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ConceptMap.first
    end
  end

  # -- recording ------------------------------------------------------------

  test "records an active map with source and target systems" do
    with_tenant(TENANT) do
      map = record_map(name: "Synthetic local to standard")
      map.reload
      assert_equal TENANT, map.tenant_identifier
      assert_equal MAP_URL, map.url
      assert_equal "active", map.status
      assert_equal LOCAL_SYSTEM, map.source_system
      assert_equal STD_SYSTEM, map.target_system
      assert_equal "Synthetic local to standard", map.name
    end
  end

  test "every publication status is accepted" do
    with_tenant(TENANT) do
      Corvid::ConceptMap::STATUSES.each_with_index do |status, i|
        assert record_map(url: "#{MAP_URL}/status-#{i}", status: status).persisted?
      end
    end
  end

  test "url source_system and target_system are required" do
    with_tenant(TENANT) do
      %i[url source_system target_system status].each do |attr|
        map = build_map(attr => nil)
        refute map.save, "#{attr} nil should be refused"
        assert map.errors[attr].any?
      end
      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "whitespace-only url source_system or target_system is refused" do
    with_tenant(TENANT) do
      %i[url source_system target_system].each do |attr|
        map = build_map(attr => "   ")
        refute map.save
        assert map.errors[attr].any?
      end
      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "url source_system and target_system must equal their own strip" do
    with_tenant(TENANT) do
      values = {
        url: "#{MAP_URL}/strip-refusal",
        source_system: LOCAL_SYSTEM,
        target_system: STD_SYSTEM
      }
      pads = [
        ->(v) { " #{v}" },
        ->(v) { "#{v} " },
        ->(v) { "#{v}\n" }
      ]
      %i[url source_system target_system].each do |attr|
        pads.each do |pad|
          map = build_map(**values.merge(attr => pad.call(values[attr])))
          refute map.save, "#{attr} padded value should be refused"
          assert map.errors[attr].any?
        end
      end
      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "url source_system and target_system refuse non-String values" do
    with_tenant(TENANT) do
      map = build_map(url: :active)
      refute map.save
      assert map.errors[:url].any?

      map = build_map(source_system: 12_345)
      refute map.save
      assert map.errors[:source_system].any?

      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "source_system must differ from target_system" do
    with_tenant(TENANT) do
      map = build_map(source_system: STD_SYSTEM, target_system: STD_SYSTEM)
      refute map.save
      assert map.errors[:target_system].any? || map.errors[:source_system].any?
      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "an unknown status is invalid and not saved" do
    with_tenant(TENANT) do
      map = build_map(status: "published")
      refute map.save
      assert map.errors[:status].any?
      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "destroying a map destroys its elements" do
    with_tenant(TENANT) do
      map = record_map
      Corvid::ConceptMapElement.create!(
        concept_map: map,
        source_code: "LOC-DEL",
        target_code: "STD-DEL",
        equivalence: "equal"
      )
      assert_equal 1, map.elements.count
      map.destroy!
      assert_equal 0, Corvid::ConceptMapElement.unscoped.count
    end
  end

  # -- uniqueness -----------------------------------------------------------

  test "two maps with the same tenant url and both nil version are refused" do
    with_tenant(TENANT) do
      record_map
      duplicate = build_map
      refute duplicate.save
      assert duplicate.errors[:url].any? || duplicate.errors[:version].any?
    end
  end

  test "the same url may appear in another tenant" do
    with_tenant(TENANT) { record_map }
    with_tenant(OTHER_TENANT) do
      assert record_map.persisted?
    end
  end

  test "the same url may differ by version within a tenant" do
    with_tenant(TENANT) do
      record_map(version: nil)
      assert record_map(version: "1").persisted?
      assert record_map(version: "2").persisted?
    end
  end

  test "version must be nil or a non-blank String equal to its own strip" do
    with_tenant(TENANT) do
      [ "", "  ", " 1", "1 " ].each_with_index do |bad, index|
        map = build_map(url: "#{MAP_URL}/version-invalid-#{index}", version: bad)
        refute map.save, "version #{bad.inspect} should be refused"
        assert map.errors[:version].any?
      end

      map = build_map(url: "#{MAP_URL}/version-not-string", version: 1)
      refute map.save
      assert map.errors[:version].any?
      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "the database rejects a blank version via insert_all" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::ConceptMap.insert_all([ raw_row(url: "#{MAP_URL}/raw-blank-version", version: "") ])
      end
      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "the database rejects a padded version via insert_all" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::ConceptMap.insert_all([ raw_row(url: "#{MAP_URL}/raw-padded-version", version: " 1 ") ])
      end
    end
  end

  # -- database constraints (bypass model validation) ---------------------

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      Corvid::ConceptMap.insert_all([ raw_row(url: "#{MAP_URL}/raw-ok") ])
      assert_equal 1, Corvid::ConceptMap.count
    end
  end

  test "the database rejects a blank url" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::ConceptMap.insert_all([ raw_row(url: "   ") ]) }
      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "the database rejects identical source and target systems" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::ConceptMap.insert_all([
          raw_row(url: "#{MAP_URL}/same-sys", source_system: STD_SYSTEM, target_system: STD_SYSTEM)
        ])
      end
    end
  end

  test "the database rejects an unknown status" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::ConceptMap.insert_all([ raw_row(url: "#{MAP_URL}/bad-st", status: "published") ]) }
    end
  end

  test "the database rejects a missing tenant identifier" do
    with_tenant(TENANT) do
      assert_db_rejects do
        Corvid::ConceptMap.unscoped.insert_all([ raw_row(tenant_identifier: nil, url: "#{MAP_URL}/no-tenant") ])
      end
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "default scope returns only maps for the current tenant" do
    with_tenant(TENANT) { record_map }
    with_tenant(OTHER_TENANT) { record_map(url: "#{MAP_URL}/other") }

    with_tenant(TENANT) do
      assert_equal 1, Corvid::ConceptMap.count
      assert_equal TENANT, Corvid::ConceptMap.first.tenant_identifier
    end
  end

  # -- tenant isolation on writes -------------------------------------------

  def assert_map_absent_in_other_tenant(url)
    with_tenant(OTHER_TENANT) do
      assert_nil Corvid::ConceptMap.find_by(url: url)
    end
  end

  def cross_tenant_map_attrs(url_suffix)
    {
      url: "#{MAP_URL}/#{url_suffix}",
      status: "active",
      source_system: LOCAL_SYSTEM,
      target_system: STD_SYSTEM,
      tenant_identifier: OTHER_TENANT
    }
  end

  test "create! with another tenant_identifier is refused and does not write under that tenant" do
    url = "#{MAP_URL}/write-create-bang"
    with_tenant(TENANT) do
      assert_raises(StandardError) do
        Corvid::ConceptMap.create!(cross_tenant_map_attrs("write-create-bang"))
      end
      assert_nil Corvid::ConceptMap.find_by(url: url)
    end
    assert_map_absent_in_other_tenant(url)
  end

  test "save with validate false and another tenant_identifier is refused" do
    url = "#{MAP_URL}/write-save-false"
    with_tenant(TENANT) do
      map = build_map(url: url)
      map.tenant_identifier = OTHER_TENANT
      assert_raises(StandardError) { map.save(validate: false) }
      assert_nil Corvid::ConceptMap.find_by(url: url)
    end
    assert_map_absent_in_other_tenant(url)
  end

  test "update! to another tenant_identifier is refused and leaves the row unchanged" do
    map = nil
    with_tenant(TENANT) { map = record_map(url: "#{MAP_URL}/write-update-bang") }

    with_tenant(TENANT) do
      assert_raises(StandardError) { map.update!(tenant_identifier: OTHER_TENANT) }
      assert_equal TENANT, map.reload.tenant_identifier
    end
    assert_map_absent_in_other_tenant(map.url)
  end

  test "update_column to another tenant_identifier is refused" do
    map = nil
    with_tenant(TENANT) { map = record_map(url: "#{MAP_URL}/write-update-column") }

    with_tenant(TENANT) do
      assert_raises(StandardError) { map.update_column(:tenant_identifier, OTHER_TENANT) }
      assert_equal TENANT, map.reload.tenant_identifier
    end
  end

  test "update_columns to another tenant_identifier is refused" do
    map = nil
    with_tenant(TENANT) { map = record_map(url: "#{MAP_URL}/write-update-columns") }

    with_tenant(TENANT) do
      assert_raises(StandardError) { map.update_columns(tenant_identifier: OTHER_TENANT) }
      assert_equal TENANT, map.reload.tenant_identifier
    end
  end

  test "create! without tenant context is refused even when tenant_identifier is assigned" do
    url = "#{MAP_URL}/write-no-context"
    Corvid::TenantContext.reset!
    assert_raises(StandardError) do
      Corvid::ConceptMap.create!(
        url: url,
        status: "active",
        source_system: LOCAL_SYSTEM,
        target_system: STD_SYSTEM,
        tenant_identifier: TENANT
      )
    end
    Corvid::TenantContext.with_tenant(TENANT) do
      assert_nil Corvid::ConceptMap.find_by(url: url)
    end
  end

  test "valid? is false when tenant_identifier differs from current tenant context" do
    with_tenant(TENANT) do
      map = build_map(url: "#{MAP_URL}/write-valid-check")
      map.tenant_identifier = OTHER_TENANT
      refute map.valid?
      assert map.errors[:tenant_identifier].any?
      assert_equal 0, Corvid::ConceptMap.count
    end
  end

  test "update_columns of a non-tenant column succeeds under the correct tenant" do
    with_tenant(TENANT) do
      map = record_map(url: "#{MAP_URL}/write-columns-ok", name: nil)
      map.update_columns(name: "Synthetic pinned name")
      assert_equal "Synthetic pinned name", map.reload.name
      assert_equal TENANT, map.tenant_identifier
    end
  end

  test "insert_all with another tenant_identifier is refused and writes nothing" do
    url = "#{MAP_URL}/write-insert-all"
    with_tenant(TENANT) do
      before = Corvid::ConceptMap.count
      assert_raises(StandardError) do
        Corvid::ConceptMap.insert_all([ raw_row(tenant_identifier: OTHER_TENANT, url: url) ])
      end
      assert_equal before, Corvid::ConceptMap.count
    end
    assert_map_absent_in_other_tenant(url)
  end

  test "upsert_all with another tenant_identifier is refused and writes nothing" do
    url = "#{MAP_URL}/write-upsert-all"
    with_tenant(TENANT) do
      before = Corvid::ConceptMap.count
      assert_raises(StandardError) do
        Corvid::ConceptMap.upsert_all(
          [ raw_row(tenant_identifier: OTHER_TENANT, url: url) ],
          unique_by: :idx_corvid_concept_maps_tenant_url_version
        )
      end
      assert_equal before, Corvid::ConceptMap.count
    end
    assert_map_absent_in_other_tenant(url)
  end

  test "update_all to another tenant_identifier is refused and writes nothing" do
    map = nil
    with_tenant(TENANT) { map = record_map(url: "#{MAP_URL}/write-update-all") }

    with_tenant(TENANT) do
      assert_raises(StandardError) { Corvid::ConceptMap.update_all(tenant_identifier: OTHER_TENANT) }
      assert_equal TENANT, map.reload.tenant_identifier
    end
  end

  test "touch on a map whose stored tenant differs from current tenant context is refused" do
    map = nil
    with_tenant(OTHER_TENANT) { map = record_map(url: "#{MAP_URL}/write-touch") }

    with_tenant(TENANT) do
      loaded = Corvid::ConceptMap.unscoped.find(map.id)
      assert_raises(StandardError) { loaded.touch }
      assert_equal map.updated_at, loaded.reload.updated_at
    end
  end
end
