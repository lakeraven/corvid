# frozen_string_literal: true

require "test_helper"

# corvid#434 (slice 1): ConceptMap source/target elements with FHIR equivalence.
class Corvid::ConceptMapElementTest < ActiveSupport::TestCase
  TENANT = "tnt_434_el"
  OTHER_TENANT = "tnt_434_el_other"

  LOCAL_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-local"
  STD_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-standard"
  MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-elements"

  def record_map(**attrs)
    Corvid::ConceptMap.create!(
      {
        url: MAP_URL,
        status: "active",
        source_system: LOCAL_SYSTEM,
        target_system: STD_SYSTEM
      }.merge(attrs)
    )
  end

  def build_element(map, **attrs)
    Corvid::ConceptMapElement.new(
      {
        concept_map: map,
        source_code: "LOC-001",
        target_code: "STD-100",
        equivalence: "equivalent"
      }.merge(attrs)
    )
  end

  def record_element(map, **attrs)
    build_element(map, **attrs).tap(&:save!)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(map, overrides = {})
    {
      tenant_identifier: TENANT,
      concept_map_id: map.id,
      source_code: "LOC-RAW",
      target_code: "STD-RAW",
      equivalence: "equal"
    }.merge(overrides)
  end

  # -- constants and schema -------------------------------------------------

  test "equivalence codes are exactly FHIR R4 ConceptMapEquivalence values" do
    expected = %w[
      relatedto equivalent equal wider subsumes narrower specializes inexact unmatched disjoint
    ]
    assert_equal expected, Corvid::ConceptMapElement::EQUIVALENCES
  end

  test "table is corvid_concept_map_elements with the pinned columns" do
    assert_equal "corvid_concept_map_elements", Corvid::ConceptMapElement.table_name
    expected = %w[
      id tenant_identifier concept_map_id source_code source_display target_code target_display
      equivalence comment created_at updated_at
    ]
    assert_equal expected.sort, Corvid::ConceptMapElement.column_names.sort
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ConceptMapElement.first
    end
  end

  # -- recording ------------------------------------------------------------

  test "records an element with codes equivalence and optional display fields" do
    with_tenant(TENANT) do
      map = record_map
      element = record_element(
        map,
        source_display: "Local one",
        target_display: "Standard hundred",
        comment: "synthetic test mapping"
      )
      element.reload
      assert_equal TENANT, element.tenant_identifier
      assert_equal map.id, element.concept_map_id
      assert_equal "LOC-001", element.source_code
      assert_equal "STD-100", element.target_code
      assert_equal "equivalent", element.equivalence
    end
  end

  test "every equivalence code is accepted when target_code rules are satisfied" do
    with_tenant(TENANT) do
      map = record_map(url: "#{MAP_URL}/equiv-all")
      Corvid::ConceptMapElement::EQUIVALENCES.each_with_index do |eq, i|
        attrs = {
          source_code: "LOC-EQ-#{i}",
          equivalence: eq
        }
        if eq == "unmatched"
          attrs[:target_code] = nil
        else
          attrs[:target_code] = "STD-EQ-#{i}"
        end
        assert record_element(map, **attrs).persisted?, eq
      end
    end
  end

  test "source_code and equivalence are required" do
    with_tenant(TENANT) do
      map = record_map
      %i[source_code equivalence].each do |attr|
        element = build_element(map, attr => nil)
        refute element.save
        assert element.errors[attr].any?
      end
    end
  end

  test "target_code is required unless equivalence is unmatched" do
    with_tenant(TENANT) do
      map = record_map
      element = build_element(map, target_code: nil, equivalence: "equal")
      refute element.save
      assert element.errors[:target_code].any?

      assert record_element(map, source_code: "LOC-UNM", target_code: nil, equivalence: "unmatched").persisted?
    end
  end

  test "unmatched requires target_code to be nil" do
    with_tenant(TENANT) do
      map = record_map
      element = build_element(map, source_code: "LOC-BAD-UNM", equivalence: "unmatched", target_code: "STD-999")
      refute element.save
      assert element.errors[:target_code].any?
    end
  end

  test "source_code and target_code must equal their own strip" do
    with_tenant(TENANT) do
      map = record_map
      values = { source_code: "LOC-STRIP", target_code: "STD-STRIP" }
      pads = [
        ->(v) { " #{v}" },
        ->(v) { "#{v} " },
        ->(v) { "#{v}\n" }
      ]
      %i[source_code target_code].each do |attr|
        pads.each do |pad|
          element = build_element(map, **values.merge(attr => pad.call(values[attr])))
          refute element.save, "#{attr} padded value should be refused"
          assert element.errors[attr].any?
        end
      end
    end
  end

  test "source_code and target_code refuse non-String values" do
    with_tenant(TENANT) do
      map = record_map
      element = build_element(map, source_code: :LOC_SYM)
      refute element.save
      assert element.errors[:source_code].any?

      element = build_element(map, source_code: "LOC-OK", target_code: 99)
      refute element.save
      assert element.errors[:target_code].any?
    end
  end

  test "whitespace-only source_code is refused" do
    with_tenant(TENANT) do
      map = record_map
      element = build_element(map, source_code: "   ")
      refute element.save
      assert element.errors[:source_code].any?
    end
  end

  test "an invalid equivalence is refused at the model" do
    with_tenant(TENANT) do
      map = record_map
      element = build_element(map, source_code: "LOC-BAD-EQ", equivalence: "EQUIVALENT")
      refute element.save
      assert element.errors[:equivalence].any?
    end
  end

  test "tenant_identifier must match the parent concept map" do
    with_tenant(TENANT) do
      map = record_map
      element = build_element(map)
      element.tenant_identifier = OTHER_TENANT
      refute element.save
      assert element.errors[:tenant_identifier].any?
    end
  end

  # -- uniqueness -----------------------------------------------------------

  test "duplicate source_code and target_code on the same map is refused" do
    with_tenant(TENANT) do
      map = record_map
      record_element(map, source_code: "LOC-DUP", target_code: "STD-DUP")
      dup = build_element(map, source_code: "LOC-DUP", target_code: "STD-DUP", equivalence: "equal")
      refute dup.save
    end
  end

  test "the same source_code may map to different target codes on one map" do
    with_tenant(TENANT) do
      map = record_map
      record_element(map, source_code: "LOC-MULTI", target_code: "STD-A", equivalence: "wider")
      assert record_element(map, source_code: "LOC-MULTI", target_code: "STD-B", equivalence: "narrower").persisted?
    end
  end

  # -- database constraints -------------------------------------------------

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      map = record_map(url: "#{MAP_URL}/raw-el")
      Corvid::ConceptMapElement.insert_all([ raw_row(map) ])
      assert_equal 1, Corvid::ConceptMapElement.count
    end
  end

  test "the database rejects an unknown equivalence" do
    with_tenant(TENANT) do
      map = record_map(url: "#{MAP_URL}/bad-eq-db")
      assert_db_rejects do
        Corvid::ConceptMapElement.insert_all([
          raw_row(map, source_code: "LOC-BAD", equivalence: "EQUIVALENT")
        ])
      end
    end
  end

  test "the database rejects unmatched with a non-null target_code" do
    with_tenant(TENANT) do
      map = record_map(url: "#{MAP_URL}/unm-db")
      assert_db_rejects do
        Corvid::ConceptMapElement.insert_all([
          raw_row(map, source_code: "LOC-UNM-BAD", equivalence: "unmatched", target_code: "STD-X")
        ])
      end
    end
  end

  test "the database rejects a blank source_code" do
    with_tenant(TENANT) do
      map = record_map(url: "#{MAP_URL}/blank-src")
      assert_db_rejects { Corvid::ConceptMapElement.insert_all([ raw_row(map, source_code: "   ") ]) }
    end
  end

  test "the database rejects a null target_code for an equivalence other than unmatched" do
    with_tenant(TENANT) do
      map = record_map(url: "#{MAP_URL}/null-tgt")
      assert_db_rejects do
        Corvid::ConceptMapElement.insert_all([
          raw_row(map, source_code: "LOC-NULL-TGT", equivalence: "equal", target_code: nil)
        ])
      end
    end
  end

  test "the database rejects a blank target_code" do
    with_tenant(TENANT) do
      map = record_map(url: "#{MAP_URL}/blank-tgt")
      assert_db_rejects do
        Corvid::ConceptMapElement.insert_all([
          raw_row(map, source_code: "LOC-BLANK-TGT", equivalence: "equal", target_code: "   ")
        ])
      end
    end
  end

  # -- associations ---------------------------------------------------------

  test "belongs_to concept_map" do
    with_tenant(TENANT) do
      map = record_map
      element = record_element(map)
      assert_equal map, element.concept_map
    end
  end
end
