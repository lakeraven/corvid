# frozen_string_literal: true

require "test_helper"

# corvid#434 (slice 1): ConceptMap/$translate semantics for synthetic code systems.
class Corvid::ConceptMapTranslationTest < ActiveSupport::TestCase
  TENANT = "tnt_434_tr"
  OTHER_TENANT = "tnt_434_tr_other"

  LOCAL_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-local"
  STD_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-standard"
  MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-translate"
  ALT_MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-translate-alt"
  MISSING_MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-translate-missing"
  DRAFT_ONLY_MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-translate-draft-only"
  UNMATCHED_TARGET_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-unmatched-target"

  def translate(**kwargs)
    Corvid::ConceptMapTranslation.translate(**kwargs)
  end

  def active_map(url: MAP_URL, version: nil, **attrs)
    Corvid::ConceptMap.create!(
      {
        url: url,
        version: version,
        status: "active",
        source_system: LOCAL_SYSTEM,
        target_system: STD_SYSTEM
      }.merge(attrs)
    )
  end

  def map_element(map, source_code:, target_code:, equivalence:, **attrs)
    Corvid::ConceptMapElement.create!(
      {
        concept_map: map,
        source_code: source_code,
        target_code: target_code,
        equivalence: equivalence
      }.merge(attrs)
    )
  end

  def seed_forward_mapping
    map = active_map
    map_element(map, source_code: "LOC-001", target_code: "STD-100", equivalence: "equivalent",
                  target_display: "Standard hundred")
    map
  end

  # -- missing input --------------------------------------------------------

  test "nil code yields missing_input without querying" do
    with_tenant(TENANT) do
      assert_equal 0, Corvid::ConceptMap.count
      result = translate(code: nil, system: LOCAL_SYSTEM)
      assert_equal false, result.result
      assert_equal :missing_input, result.outcome
      assert_empty result.matches
    end
  end

  test "blank system yields missing_input" do
    with_tenant(TENANT) do
      result = translate(code: "LOC-001", system: "  ")
      assert_equal :missing_input, result.outcome
      refute result.result
    end
  end

  test "non-string code yields missing_input" do
    with_tenant(TENANT) do
      result = translate(code: 12_345, system: LOCAL_SYSTEM)
      assert_equal :missing_input, result.outcome
    end
  end

  test "missing_input message does not echo the submitted code" do
    code = "LOC-ECHO-XYZZY-434"
    result = translate(code: code, system: nil)
    assert_equal :missing_input, result.outcome
    refute_includes result.message, code
  end

  # -- unknown system -------------------------------------------------------

  test "unknown source system yields unknown_system with no matches" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(code: "LOC-001", system: "http://example.org/fhir/CodeSystem/unknown")
      refute result.result
      assert_equal :unknown_system, result.outcome
      assert_empty result.matches
    end
  end

  test "only a draft map for the system yields unknown_system" do
    with_tenant(TENANT) do
      Corvid::ConceptMap.create!(
        url: MAP_URL,
        status: "draft",
        source_system: LOCAL_SYSTEM,
        target_system: STD_SYSTEM
      )
      map_element(Corvid::ConceptMap.first, source_code: "LOC-001", target_code: "STD-100",
                    equivalence: "equivalent")

      result = translate(code: "LOC-001", system: LOCAL_SYSTEM)
      assert_equal :unknown_system, result.outcome
    end
  end

  # -- no mapping -----------------------------------------------------------

  test "active map without an element for the code yields no_mapping" do
    with_tenant(TENANT) do
      active_map
      result = translate(code: "LOC-999", system: LOCAL_SYSTEM)
      refute result.result
      assert_equal :no_mapping, result.outcome
      assert_empty result.matches
    end
  end

  # -- unmatched / disjoint -------------------------------------------------

  test "only unmatched elements yields unmatched with matches returned" do
    with_tenant(TENANT) do
      map = active_map
      map_element(map, source_code: "LOC-UNM", target_code: nil, equivalence: "unmatched")
      result = translate(code: "LOC-UNM", system: LOCAL_SYSTEM)
      refute result.result
      assert_equal :unmatched, result.outcome
      assert_equal 1, result.matches.size
      assert_equal "unmatched", result.matches.first.equivalence
    end
  end

  test "only disjoint elements yields unmatched outcome" do
    with_tenant(TENANT) do
      map = active_map
      map_element(map, source_code: "LOC-DIS", target_code: "STD-DIS", equivalence: "disjoint")
      result = translate(code: "LOC-DIS", system: LOCAL_SYSTEM)
      assert_equal :unmatched, result.outcome
      refute result.result
    end
  end

  # -- forward success ------------------------------------------------------

  test "forward translate returns mapped with target system code and equivalence" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(code: "LOC-001", system: LOCAL_SYSTEM)
      assert result.result
      assert_equal :mapped, result.outcome
      match = result.matches.first
      assert_equal "equivalent", match.equivalence
      assert_equal STD_SYSTEM, match.system
      assert_equal "STD-100", match.code
      assert_equal "Standard hundred", match.display
      assert_equal MAP_URL, match.source
    end
  end

  test "forward translate is case-sensitive for codes" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(code: "loc-001", system: LOCAL_SYSTEM)
      assert_equal :no_mapping, result.outcome
    end
  end

  test "forward translate is case-sensitive for systems" do
    with_tenant(TENANT) do
      seed_forward_mapping
      trailing = "#{LOCAL_SYSTEM}/"
      result = translate(code: "LOC-001", system: trailing)
      assert_equal :unknown_system, result.outcome
    end
  end

  # -- filters --------------------------------------------------------------

  test "target_system parameter restricts to maps with that target" do
    with_tenant(TENANT) do
      other_target = "http://example.org/fhir/CodeSystem/synthetic-other"
      active_map(target_system: STD_SYSTEM)
      active_map(url: ALT_MAP_URL, target_system: other_target)
      map = Corvid::ConceptMap.find_by!(url: MAP_URL)
      map_element(map, source_code: "LOC-001", target_code: "STD-100", equivalence: "equal")

      result = translate(code: "LOC-001", system: LOCAL_SYSTEM, target_system: other_target)
      assert_equal :no_mapping, result.outcome
    end
  end

  test "url parameter restricts to that concept map" do
    with_tenant(TENANT) do
      seed_forward_mapping
      active_map(url: ALT_MAP_URL)
      alt = Corvid::ConceptMap.find_by!(url: ALT_MAP_URL)
      map_element(alt, source_code: "LOC-001", target_code: "STD-ALT", equivalence: "equal")

      result = translate(code: "LOC-001", system: LOCAL_SYSTEM, url: ALT_MAP_URL)
      assert_equal :mapped, result.outcome
      assert_equal "STD-ALT", result.matches.first.code
    end
  end

  test "url filter for a url no active map has yields unknown_system" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(code: "LOC-001", system: LOCAL_SYSTEM, url: MISSING_MAP_URL)
      refute result.result
      assert_equal :unknown_system, result.outcome
      assert_empty result.matches
    end
  end

  test "url filter for a draft-only map url yields unknown_system when another active map exists" do
    with_tenant(TENANT) do
      seed_forward_mapping
      draft = Corvid::ConceptMap.create!(
        url: DRAFT_ONLY_MAP_URL,
        status: "draft",
        source_system: LOCAL_SYSTEM,
        target_system: STD_SYSTEM
      )
      map_element(draft, source_code: "LOC-001", target_code: "STD-DRAFT", equivalence: "equal")

      result = translate(code: "LOC-001", system: LOCAL_SYSTEM, url: DRAFT_ONLY_MAP_URL)
      refute result.result
      assert_equal :unknown_system, result.outcome
      assert_empty result.matches
    end
  end

  test "target_system filter with no active map for that target yields unknown_system" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(code: "LOC-001", system: LOCAL_SYSTEM, target_system: UNMATCHED_TARGET_SYSTEM)
      refute result.result
      assert_equal :unknown_system, result.outcome
      assert_empty result.matches
    end
  end

  test "reverse target_system filter with no matching source system yields unknown_system" do
    with_tenant(TENANT) do
      seed_forward_mapping
      other_source = "http://example.org/fhir/CodeSystem/synthetic-missing-source"
      result = translate(
        code: "STD-100",
        system: STD_SYSTEM,
        reverse: true,
        target_system: other_source
      )
      refute result.result
      assert_equal :unknown_system, result.outcome
      assert_empty result.matches
    end
  end

  test "code with NUL byte yields missing_input" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(code: "LOC\u0000", system: LOCAL_SYSTEM)
      refute result.result
      assert_equal :missing_input, result.outcome
      assert_empty result.matches
    end
  end

  test "system with NUL byte yields missing_input" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(code: "LOC-001", system: "#{LOCAL_SYSTEM}\u0000")
      refute result.result
      assert_equal :missing_input, result.outcome
    end
  end

  test "url filter with NUL byte yields missing_input" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(code: "LOC-001", system: LOCAL_SYSTEM, url: "#{MAP_URL}\u0000")
      refute result.result
      assert_equal :missing_input, result.outcome
    end
  end

  test "target_system filter with NUL byte yields missing_input" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(
        code: "LOC-001",
        system: LOCAL_SYSTEM,
        target_system: "#{STD_SYSTEM}\u0000"
      )
      refute result.result
      assert_equal :missing_input, result.outcome
    end
  end

  test "same url returns nil version matches before non-nil version" do
    with_tenant(TENANT) do
      shared_url = "http://example.org/fhir/ConceptMap/synthetic-version-order"
      map_v2 = active_map(url: shared_url, version: "2")
      el_v2 = map_element(map_v2, source_code: "LOC-V", target_code: "STD-TWO", equivalence: "equal")
      map_nil = active_map(url: shared_url, version: nil)
      el_nil = map_element(map_nil, source_code: "LOC-V", target_code: "STD-NIL", equivalence: "relatedto")

      result = translate(code: "LOC-V", system: LOCAL_SYSTEM)
      assert_equal %w[STD-NIL STD-TWO], result.matches.map(&:code)
      assert_operator el_v2.id, :<, el_nil.id
    end
  end

  # -- reverse --------------------------------------------------------------

  test "reverse translate inverts wider to narrower" do
    with_tenant(TENANT) do
      map = active_map
      map_element(map, source_code: "LOC-WIDE", target_code: "STD-WIDE", equivalence: "wider")
      result = translate(code: "STD-WIDE", system: STD_SYSTEM, reverse: true)
      assert_equal :mapped, result.outcome
      assert_equal "narrower", result.matches.first.equivalence
      assert_equal LOCAL_SYSTEM, result.matches.first.system
      assert_equal "LOC-WIDE", result.matches.first.code
    end
  end

  test "reverse translate inverts subsumes and specializes" do
    with_tenant(TENANT) do
      map = active_map
      map_element(map, source_code: "LOC-SUB", target_code: "STD-SUB", equivalence: "subsumes")
      result = translate(code: "STD-SUB", system: STD_SYSTEM, reverse: true)
      assert_equal "specializes", result.matches.first.equivalence
    end
  end

  test "unmatched elements never match in reverse" do
    with_tenant(TENANT) do
      map = active_map
      map_element(map, source_code: "LOC-UNM-REV", target_code: nil, equivalence: "unmatched")
      map_element(map, source_code: "LOC-OK", target_code: "STD-OK", equivalence: "equal")

      ok = translate(code: "STD-OK", system: STD_SYSTEM, reverse: true)
      assert_equal :mapped, ok.outcome
      assert_equal 1, ok.matches.size
      assert_equal "LOC-OK", ok.matches.first.code
      assert_equal "equal", ok.matches.first.equivalence

      none = translate(code: "STD-NONE", system: STD_SYSTEM, reverse: true)
      assert_equal :no_mapping, none.outcome
      assert_empty none.matches

      [ ok, none ].each do |res|
        res.matches.each { |m| refute_equal "unmatched", m.equivalence }
      end
    end
  end

  test "round trip forward then reverse preserves equivalent equivalence" do
    with_tenant(TENANT) do
      seed_forward_mapping
      forward = translate(code: "LOC-001", system: LOCAL_SYSTEM)
      reverse = translate(code: forward.matches.first.code, system: STD_SYSTEM, reverse: true)
      assert_equal :mapped, reverse.outcome
      assert_equal "LOC-001", reverse.matches.first.code
      assert_equal "equivalent", reverse.matches.first.equivalence
    end
  end

  # -- ordering -------------------------------------------------------------

  test "matches are ordered by map url then version then element id" do
    with_tenant(TENANT) do
      map_a = active_map(url: "http://example.org/fhir/ConceptMap/synthetic-a", version: "2")
      map_b = active_map(url: "http://example.org/fhir/ConceptMap/synthetic-b", version: "1")
      el_b = map_element(map_b, source_code: "LOC-ORD", target_code: "STD-1", equivalence: "equal")
      el_a = map_element(map_a, source_code: "LOC-ORD", target_code: "STD-2", equivalence: "relatedto")
      result = translate(code: "LOC-ORD", system: LOCAL_SYSTEM)
      ids = result.matches.map(&:code)
      assert_equal %w[STD-2 STD-1], ids
      assert_operator el_a.id, :>, el_b.id
    end
  end

  test "multiple elements on one map for the same source code are ordered by element id" do
    with_tenant(TENANT) do
      map = active_map
      map_element(map, source_code: "LOC-SAME", target_code: "STD-Z", equivalence: "equal")
      map_element(map, source_code: "LOC-SAME", target_code: "STD-A", equivalence: "relatedto")
      result = translate(code: "LOC-SAME", system: LOCAL_SYSTEM)
      assert_equal %w[STD-Z STD-A], result.matches.map(&:code)
    end
  end

  test "reverse with target_system restricts to maps with that source system" do
    with_tenant(TENANT) do
      other_source = "http://example.org/fhir/CodeSystem/synthetic-other"
      active_map(source_system: LOCAL_SYSTEM, target_system: STD_SYSTEM)
      map_local = Corvid::ConceptMap.find_by!(source_system: LOCAL_SYSTEM, url: MAP_URL)
      map_element(map_local, source_code: "LOC-100", target_code: "STD-100", equivalence: "equal")

      active_map(url: ALT_MAP_URL, source_system: other_source, target_system: STD_SYSTEM)
      map_other = Corvid::ConceptMap.find_by!(url: ALT_MAP_URL)
      map_element(map_other, source_code: "OTH-100", target_code: "STD-100", equivalence: "equal")

      result = translate(code: "STD-100", system: STD_SYSTEM, reverse: true, target_system: LOCAL_SYSTEM)
      assert_equal :mapped, result.outcome
      assert_equal 1, result.matches.size
      assert_equal "LOC-100", result.matches.first.code
      assert_equal LOCAL_SYSTEM, result.matches.first.system
    end
  end

  test "unknown_system and no_mapping messages differ" do
    with_tenant(TENANT) do
      seed_forward_mapping
      unknown = translate(code: "LOC-001", system: "http://example.org/fhir/CodeSystem/unknown")
      no_map = translate(code: "LOC-999", system: LOCAL_SYSTEM)
      assert_equal :unknown_system, unknown.outcome
      assert_equal :no_mapping, no_map.outcome
      assert_predicate unknown.message, :present?
      assert_predicate no_map.message, :present?
      assert_not_equal unknown.message, no_map.message
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "maps in another tenant are not used" do
    with_tenant(OTHER_TENANT) do
      map = active_map
      map_element(map, source_code: "LOC-001", target_code: "STD-100", equivalence: "equivalent")
    end
    with_tenant(TENANT) do
      result = translate(code: "LOC-001", system: LOCAL_SYSTEM)
      assert_equal :unknown_system, result.outcome
    end
  end

  test "translate raises MissingTenantContextError without tenant context" do
    Corvid::TenantContext.reset!
    assert_raises(Corvid::MissingTenantContextError) do
      translate(code: "LOC-001", system: LOCAL_SYSTEM)
    end
  end

  # -- frozen result --------------------------------------------------------

  test "translation result and matches are frozen" do
    with_tenant(TENANT) do
      seed_forward_mapping
      result = translate(code: "LOC-001", system: LOCAL_SYSTEM)
      assert_predicate result, :frozen?
      assert_predicate result.matches, :frozen?
      assert_predicate result.matches.first, :frozen?
    end
  end

  test "mapped and no_mapping outcomes use stable distinct messages" do
    with_tenant(TENANT) do
      seed_forward_mapping
      mapped = translate(code: "LOC-001", system: LOCAL_SYSTEM)
      missing = translate(code: "LOC-NONE", system: LOCAL_SYSTEM)
      assert_predicate mapped.message, :present?
      refute_includes mapped.message, "LOC-001"
      assert_not_equal mapped.message, missing.message
    end
  end

  test "at least one non-unmatched non-disjoint match makes result true" do
    with_tenant(TENANT) do
      map = active_map
      map_element(map, source_code: "LOC-MIX", target_code: "STD-GOOD", equivalence: "equal")
      map_element(map, source_code: "LOC-MIX", target_code: "STD-BAD", equivalence: "disjoint")
      result = translate(code: "LOC-MIX", system: LOCAL_SYSTEM)
      assert result.result
      assert_equal :mapped, result.outcome
      assert_equal 2, result.matches.size
    end
  end
end
