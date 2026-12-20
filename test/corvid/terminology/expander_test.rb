# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::ExpanderTest < ActiveSupport::TestCase
  FIXTURES = File.expand_path("../../fixtures/terminology", __dir__)
  IHS_URL = "http://example.org/fhir/CodeSystem/ihs-local-fixture"
  IHS_VERSION = "2026.1"
  SNOMED_URL = "http://snomed.info/sct"
  LOINC_URL = "http://loinc.org"

  setup do
    @registry = Corvid::Terminology::Registry.new
    @snomed = load_code_system("snomed_fixture.json")
    @loinc = load_code_system("loinc_fixture.json")
    @ihs = build_ihs_code_system
    @registry.register(@snomed)
    @registry.register(@loinc)
    @registry.register(@ihs)
    @expander = Corvid::Terminology::Expander.new(registry: @registry, max_expansion_size: 10_000)
  end

  test "implicit SNOMED isa url expands code and descendants" do
    url = "http://snomed.info/sct?fhir_vs=isa/73211009"
    result = @expander.expand(url: url)
    codes = expansion_codes(result)
    assert_includes codes, [ SNOMED_URL, "73211009" ]
    assert_includes codes, [ SNOMED_URL, "44054006" ]
    assert_includes codes, [ SNOMED_URL, "46635009" ]
    refute_includes codes, [ SNOMED_URL, "271737000" ]
    assert_equal url, result["url"]
    assert_equal "active", result["status"]
  end

  test "unknown implicit value set url raises unknown_value_set" do
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(url: "http://example.org/fhir/ValueSet/unknown")
    end
    assert_equal :unknown_value_set, error.reason
  end

  test "compose include with concept codes" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77", concepts: %w[4548-4])
    result = @expander.expand(vs)
    assert_equal [ [ LOINC_URL, "4548-4" ] ], expansion_codes(result)
  end

  test "unknown code in compose raises unknown_code" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77", concepts: %w[MISSING-CODE])
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs)
    end
    assert_equal :unknown_code, error.reason
  end

  test "missing system in compose raises unsupported_compose" do
    vs = {
      "resourceType" => "ValueSet",
      "compose" => { "include" => [ { "concept" => [ { "code" => "4548-4" } ] } ] }
    }
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs)
    end
    assert_equal :unsupported_compose, error.reason
  end

  test "valueSet reference in compose raises unsupported_compose" do
    vs = {
      "resourceType" => "ValueSet",
      "compose" => {
        "include" => [ { "system" => LOINC_URL, "valueSet" => [ "http://example.org/fhir/ValueSet/ref" ] } ]
      }
    }
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs)
    end
    assert_equal :unsupported_compose, error.reason
  end

  test "unsupported filter property raises unsupported_filter" do
    vs = value_set_with_include(
      system: SNOMED_URL,
      filters: [ { "property" => "designation", "op" => "is-a", "value" => "73211009" } ]
    )
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs)
    end
    assert_equal :unsupported_filter, error.reason
  end

  test "unsupported filter op raises unsupported_filter" do
    vs = value_set_with_include(
      system: SNOMED_URL,
      filters: [ { "property" => "concept", "op" => "regex", "value" => "73211009" } ]
    )
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs)
    end
    assert_equal :unsupported_filter, error.reason
  end

  test "is-a filter intersects concept list" do
    vs = value_set_with_include(
      system: SNOMED_URL,
      concepts: %w[73211009 271737000],
      filters: [ { "property" => "concept", "op" => "is-a", "value" => "73211009" } ]
    )
    result = @expander.expand(vs)
    codes = expansion_codes(result).map(&:last)
    assert_equal %w[73211009], codes
  end

  test "concept list with descendent-of filter keeps only listed descendants" do
    vs = value_set_with_include(
      system: SNOMED_URL,
      concepts: %w[44054006 271737000],
      filters: [ { "property" => "concept", "op" => "descendent-of", "value" => "73211009" } ]
    )
    result = @expander.expand(vs)
    codes = expansion_codes(result).map(&:last)
    assert_equal %w[44054006], codes
  end

  test "descendent-of filter omits filter code" do
    vs = value_set_with_include(
      system: SNOMED_URL,
      filters: [ { "property" => "concept", "op" => "descendent-of", "value" => "73211009" } ]
    )
    result = @expander.expand(vs)
    codes = expansion_codes(result).map(&:last)
    assert_equal %w[44054006 46635009], codes.sort
  end

  test "filter value not in code system raises unknown_code" do
    vs = value_set_with_include(
      system: SNOMED_URL,
      filters: [ { "property" => "concept", "op" => "is-a", "value" => "00000000" } ]
    )
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs)
    end
    assert_equal :unknown_code, error.reason
  end

  test "include without concept or filter expands all codes in system" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77")
    result = @expander.expand(vs)
    assert_equal 2, result.dig("expansion", "total")
  end

  test "compose exclude subtracts codes" do
    vs = {
      "resourceType" => "ValueSet",
      "compose" => {
        "include" => [ { "system" => LOINC_URL, "version" => "2.77" } ],
        "exclude" => [ { "system" => LOINC_URL, "version" => "2.77", "concept" => [ { "code" => "2345-7" } ] } ]
      }
    }
    result = @expander.expand(vs)
    assert_equal [ [ LOINC_URL, "4548-4" ] ], expansion_codes(result)
  end

  test "text filter matches display case-insensitively" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77")
    result = @expander.expand(vs, filter: "hemoglobin a1c")
    assert_equal [ [ LOINC_URL, "4548-4" ] ], expansion_codes(result)
    assert expansion_parameter(result, "filter")["valueString"] == "hemoglobin a1c"
  end

  test "active_only excludes inactive concepts" do
    inactive_cs = build_inactive_fixture_code_system
    registry = Corvid::Terminology::Registry.new
    registry.register(inactive_cs)
    expander = Corvid::Terminology::Expander.new(registry: registry)
    vs = value_set_with_include(system: inactive_cs.url, version: inactive_cs.version)
    result = expander.expand(vs, active_only: true)
    codes = expansion_codes(result).map(&:last)
    assert_equal [ "ACTIVE-1" ], codes
  end

  test "active_only with unknown status concept raises concept_status_unknown" do
    unknown_cs = build_unknown_status_code_system
    registry = Corvid::Terminology::Registry.new
    registry.register(unknown_cs)
    expander = Corvid::Terminology::Expander.new(registry: registry)
    vs = value_set_with_include(system: unknown_cs.url, version: unknown_cs.version)
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      expander.expand(vs, active_only: true)
    end
    assert_equal :concept_status_unknown, error.reason
  end

  test "inactive concepts include inactive flag when active_only false" do
    inactive_cs = build_inactive_fixture_code_system
    registry = Corvid::Terminology::Registry.new
    registry.register(inactive_cs)
    expander = Corvid::Terminology::Expander.new(registry: registry)
    vs = value_set_with_include(system: inactive_cs.url, version: inactive_cs.version)
    result = expander.expand(vs, active_only: false)
    retired = result["expansion"]["contains"].find { |c| c["code"] == "RETIRED-1" }
    refute_nil retired
    assert_equal true, retired["inactive"]
  end

  test "non-integer count raises invalid_parameter" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77")
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs, count: "100")
    end
    assert_equal :invalid_parameter, error.reason
  end

  test "negative count and offset raise invalid_parameter" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77")
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs, count: -1)
    end
    assert_equal :invalid_parameter, error.reason

    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs, offset: -5)
    end
    assert_equal :invalid_parameter, error.reason
  end

  test "paging returns slice and total before paging" do
    vs = value_set_with_include(system: IHS_URL, version: IHS_VERSION)
    result = @expander.expand(vs, count: 100, offset: 100)
    assert_equal 500, result.dig("expansion", "total")
    assert_equal 100, result.dig("expansion", "offset")
    assert_equal 100, result["expansion"]["contains"].size
    assert_equal "LOCAL-0101", result["expansion"]["contains"].first["code"]
  end

  test "count nil beyond max_expansion_size raises too_costly never truncates" do
    small_registry = Corvid::Terminology::Registry.new
    small_registry.register(@ihs)
    expander = Corvid::Terminology::Expander.new(registry: small_registry, max_expansion_size: 100)
    vs = value_set_with_include(system: IHS_URL, version: IHS_VERSION)
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      expander.expand(vs, count: nil, offset: 0)
    end
    assert_equal :too_costly, error.reason
  end

  test "count greater than max_expansion_size raises too_costly" do
    vs = value_set_with_include(system: IHS_URL, version: IHS_VERSION)
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs, count: 10_001)
    end
    assert_equal :too_costly, error.reason
  end

  test "expansion order is deterministic by system then code" do
    vs = {
      "resourceType" => "ValueSet",
      "compose" => {
        "include" => [
          { "system" => LOINC_URL, "version" => "2.77" },
          { "system" => SNOMED_URL, "concept" => [ { "code" => "271737000" } ] }
        ]
      }
    }
    result = @expander.expand(vs)
    pairs = expansion_codes(result)
    assert_equal pairs.sort, pairs
  end

  test "expansion identifier stable for same inputs and code system versions" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77", concepts: %w[4548-4])
    first = @expander.expand(vs, filter: "HbA1c", count: 10, offset: 0, active_only: false)
    second = @expander.expand(vs, filter: "HbA1c", count: 10, offset: 0, active_only: false)
    assert_equal first.dig("expansion", "identifier"), second.dig("expansion", "identifier")
    assert_match(/\Aurn:corvid:expansion:[0-9a-f]{64}\z/, first.dig("expansion", "identifier"))
  end

  test "expansion identifier changes when code system version changes" do
    vs = value_set_with_include(system: SNOMED_URL, concepts: %w[73211009])
    first = @expander.expand(vs)

    alt_hash = JSON.parse(File.read(File.join(FIXTURES, "snomed_fixture.json")))
    alt_hash["version"] = "http://snomed.info/sct/900000000000207008/version/20260101"
    alt_registry = Corvid::Terminology::Registry.new
    alt_registry.register(Corvid::Terminology::CodeSystem.from_fhir(alt_hash))
    alt_expander = Corvid::Terminology::Expander.new(registry: alt_registry)
    second = alt_expander.expand(vs)

    refute_equal first.dig("expansion", "identifier"), second.dig("expansion", "identifier")
  end

  test "expansion parameters include used-codesystem sorted and flags" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77", concepts: %w[4548-4])
    result = @expander.expand(vs, active_only: true, include_designations: true, count: 1, offset: 0)
    params = result.dig("expansion", "parameter")
    used = params.select { |p| p["name"] == "used-codesystem" }.map { |p| p["valueUri"] }
    assert_equal [ "#{LOINC_URL}|2.77" ], used
    assert params.any? { |p| p["name"] == "activeOnly" && p["valueBoolean"] == true }
    assert params.any? { |p| p["name"] == "includeDesignations" && p["valueBoolean"] == true }
    assert params.any? { |p| p["name"] == "count" && p["valueInteger"] == 1 }
    assert params.any? { |p| p["name"] == "offset" && p["valueInteger"] == 0 }
  end

  test "designations only when include_designations true" do
    vs = value_set_with_include(system: SNOMED_URL, concepts: %w[44054006])
    without = @expander.expand(vs, include_designations: false)
    entry = without["expansion"]["contains"].first
    refute entry.key?("designation")

    with = @expander.expand(vs, include_designations: true)
    entry = with["expansion"]["contains"].first
    assert entry["designation"].is_a?(Array)
    assert_equal "Type II diabetes mellitus", entry["designation"].first["value"]
  end

  test "contains entries carry system version code and display" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77", concepts: %w[4548-4])
    entry = @expander.expand(vs)["expansion"]["contains"].first
    assert_equal LOINC_URL, entry["system"]
    assert_equal "2.77", entry["version"]
    assert_equal "4548-4", entry["code"]
    assert_match(/Hemoglobin A1c/, entry["display"])
  end

  test "unknown code system in compose raises unknown_code_system" do
    vs = value_set_with_include(system: "http://example.org/not-loaded", concepts: %w[A])
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(vs)
    end
    assert_equal :unknown_code_system, error.reason
  end

  test "input value set metadata copied to output" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77", concepts: %w[4548-4]).merge(
      "url" => "http://example.org/fhir/ValueSet/loinc-a1c",
      "version" => "fixture-1",
      "name" => "LOINC A1c fixture",
      "status" => "draft"
    )
    result = @expander.expand(vs)
    assert_equal "http://example.org/fhir/ValueSet/loinc-a1c", result["url"]
    assert_equal "fixture-1", result["version"]
    assert_equal "LOINC A1c fixture", result["name"]
    assert_equal "draft", result["status"]
  end

  test "expansion timestamp is ISO 8601" do
    vs = value_set_with_include(system: LOINC_URL, version: "2.77", concepts: %w[4548-4])
    ts = @expander.expand(vs).dig("expansion", "timestamp")
    assert_match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/, ts)
  end

  test "whole-system include over content fragment raises incomplete_code_system" do
    version = "2.77-fragment-spec"
    expander = expander_for_code_system(build_loinc_code_system(version: version, content: "fragment"))
    vs = value_set_with_include(system: LOINC_URL, version: version)
    error = assert_raises(Corvid::Terminology::ExpansionError) { expander.expand(vs) }
    assert_equal :incomplete_code_system, error.reason
    assert_includes error.message, "#{LOINC_URL}|#{version}"
  end

  test "whole-system include over code system without content raises incomplete_code_system" do
    version = "2.77-no-content-spec"
    expander = expander_for_code_system(build_loinc_code_system(version: version, content: nil))
    vs = value_set_with_include(system: LOINC_URL, version: version)
    error = assert_raises(Corvid::Terminology::ExpansionError) { expander.expand(vs) }
    assert_equal :incomplete_code_system, error.reason
    assert_includes error.message, "#{LOINC_URL}|#{version}"
  end

  test "is-a filter over content fragment raises incomplete_code_system" do
    version = "2.77-fragment-filter-spec"
    expander = expander_for_code_system(build_loinc_code_system(version: version, content: "fragment"))
    vs = value_set_with_include(
      system: LOINC_URL,
      version: version,
      filters: [ { "property" => "concept", "op" => "is-a", "value" => "4548-4" } ]
    )
    error = assert_raises(Corvid::Terminology::ExpansionError) { expander.expand(vs) }
    assert_equal :incomplete_code_system, error.reason
    assert_includes error.message, "#{LOINC_URL}|#{version}"
  end

  test "enumerated concept list over content fragment expands normally" do
    version = "2.77-fragment-enum-spec"
    expander = expander_for_code_system(build_loinc_code_system(version: version, content: "fragment"))
    vs = value_set_with_include(system: LOINC_URL, version: version, concepts: %w[4548-4])
    result = expander.expand(vs)
    assert_equal [ [ LOINC_URL, "4548-4" ] ], expansion_codes(result)
  end

  test "implicit SNOMED isa url over content fragment raises incomplete_code_system" do
    hash = JSON.parse(File.read(File.join(FIXTURES, "snomed_fixture.json")))
    hash["content"] = "fragment"
    expander = expander_for_code_system(Corvid::Terminology::CodeSystem.from_fhir(hash))
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      expander.expand(url: "http://snomed.info/sct?fhir_vs=isa/73211009")
    end
    assert_equal :incomplete_code_system, error.reason
    assert_includes error.message, SNOMED_URL
    assert_includes error.message, hash["version"]
  end

  test "is-a filter over complete system with hierarchyMeaning part-of raises unsupported_filter" do
    hash = JSON.parse(File.read(File.join(FIXTURES, "snomed_fixture.json")))
    hash["hierarchyMeaning"] = "part-of"
    expander = expander_for_code_system(Corvid::Terminology::CodeSystem.from_fhir(hash))
    vs = value_set_with_include(
      system: SNOMED_URL,
      filters: [ { "property" => "concept", "op" => "is-a", "value" => "73211009" } ]
    )
    error = assert_raises(Corvid::Terminology::ExpansionError) { expander.expand(vs) }
    assert_equal :unsupported_filter, error.reason
  end

  test "is-a filter over complete system without hierarchyMeaning raises unsupported_filter" do
    hash = JSON.parse(File.read(File.join(FIXTURES, "snomed_fixture.json")))
    hash.delete("hierarchyMeaning")
    expander = expander_for_code_system(Corvid::Terminology::CodeSystem.from_fhir(hash))
    vs = value_set_with_include(
      system: SNOMED_URL,
      filters: [ { "property" => "concept", "op" => "is-a", "value" => "73211009" } ]
    )
    error = assert_raises(Corvid::Terminology::ExpansionError) { expander.expand(vs) }
    assert_equal :unsupported_filter, error.reason
  end

  private

  def expander_for_code_system(code_system)
    registry = Corvid::Terminology::Registry.new
    registry.register(code_system)
    Corvid::Terminology::Expander.new(registry: registry)
  end

  def build_loinc_code_system(version:, content:)
    hash = {
      "url" => LOINC_URL,
      "version" => version,
      "hierarchyMeaning" => "is-a",
      "concept" => [
        {
          "code" => "4548-4",
          "display" => "Hemoglobin A1c/Hemoglobin.total in Blood",
          "property" => [ { "code" => "status", "valueCode" => "active" } ]
        },
        {
          "code" => "2345-7",
          "display" => "Glucose [Mass/volume] in Serum or Plasma",
          "property" => [ { "code" => "status", "valueCode" => "active" } ]
        }
      ]
    }
    hash["content"] = content unless content.nil?
    Corvid::Terminology::CodeSystem.from_fhir(hash)
  end

  def load_code_system(filename)
    Corvid::Terminology::CodeSystem.from_fhir(
      JSON.parse(File.read(File.join(FIXTURES, filename)))
    )
  end

  def build_ihs_code_system
    concepts = (1..500).map do |n|
      num = format("%04d", n)
      {
        "code" => "LOCAL-#{num}",
        "display" => "Fixture local concept #{num}",
        "property" => [ { "code" => "status", "valueCode" => "active" } ]
      }
    end
    Corvid::Terminology::CodeSystem.from_fhir(
      "url" => IHS_URL,
      "version" => IHS_VERSION,
      "content" => "complete",
      "hierarchyMeaning" => "is-a",
      "concept" => concepts
    )
  end

  def build_inactive_fixture_code_system
    Corvid::Terminology::CodeSystem.from_fhir(
      "url" => "http://example.org/fhir/CodeSystem/inactive-fixture",
      "version" => "1.0",
      "content" => "complete",
      "hierarchyMeaning" => "is-a",
      "concept" => [
        { "code" => "ACTIVE-1", "display" => "Active concept", "property" => [ { "code" => "status", "valueCode" => "active" } ] },
        { "code" => "RETIRED-1", "display" => "Retired concept", "property" => [ { "code" => "status", "valueCode" => "retired" } ] }
      ]
    )
  end

  def build_unknown_status_code_system
    Corvid::Terminology::CodeSystem.from_fhir(
      "url" => "http://example.org/fhir/CodeSystem/unknown-status-fixture",
      "version" => "1.0",
      "content" => "complete",
      "hierarchyMeaning" => "is-a",
      "concept" => [
        { "code" => "UNK-1", "display" => "No status property" }
      ]
    )
  end

  def value_set_with_include(system:, version: nil, concepts: nil, filters: nil)
    include = { "system" => system }
    include["version"] = version if version
    include["concept"] = concepts.map { |c| { "code" => c } } if concepts
    include["filter"] = filters if filters
    { "resourceType" => "ValueSet", "compose" => { "include" => [ include ] } }
  end

  def expansion_codes(value_set)
    value_set.fetch("expansion").fetch("contains").map { |c| [ c["system"], c["code"] ] }
  end

  def expansion_parameter(value_set, name)
    value_set.fetch("expansion").fetch("parameter").find { |p| p["name"] == name }
  end
end
