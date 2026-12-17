# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::ExpanderHardeningTest < ActiveSupport::TestCase
  URL = "http://example.org/fhir/CodeSystem/hardening"
  VERSION = "1"

  setup do
    @registry = Corvid::Terminology::Registry.new
    @registry.register(code_system(URL, VERSION, [
      concept("A1", "Alpha one", "active", [ "B1" ]),
      concept("RETIRED-1", "Retired concept", "retired"),
      concept("404", "Numeric looking code", "active")
    ]))
    @expander = Corvid::Terminology::Expander.new(registry: @registry)
  end

  test "value set resourceType other than ValueSet is invalid_parameter" do
    vs = value_set_include("concept" => [ { "code" => "A1" } ])
    vs["resourceType"] = "CodeSystem"
    error = assert_raises(Corvid::Terminology::ExpansionError) { @expander.expand(vs) }
    assert_equal :invalid_parameter, error.reason
    assert_match(/resourceType/, error.message)
  end

  test "compose allows only the supported keys and names the rejected key" do
    assert_unsupported_key(compose_value_set("lockedDate" => "2020-01-01"), "lockedDate")
    assert_unsupported_key(value_set_include("valueSet" => [ "http://example.org/fhir/ValueSet/ref" ]), "valueSet")
    assert_unsupported_key(
      value_set_include("concept" => [ { "code" => "A1", "designation" => [ { "value" => "Alias" } ] } ]),
      "designation"
    )
    assert_unsupported_key(value_set_include("extension" => [ { "url" => "urn:example:ext" } ]), "extension")
  end

  test "compose inactive false behaves as activeOnly and must be boolean" do
    vs = value_set_include
    vs["compose"]["inactive"] = false
    result = @expander.expand(vs)
    assert_equal %w[404 A1 B1], expansion_codes(result)
    assert_equal true, expansion_parameter(result, "activeOnly")["valueBoolean"]

    unknown = registry_for(code_system(
      "http://example.org/fhir/CodeSystem/unknown-status",
      "1",
      [ { "code" => "UNK-1", "display" => "No status" } ]
    ))
    unknown_vs = include_for("http://example.org/fhir/CodeSystem/unknown-status", "1")
    unknown_vs["compose"]["inactive"] = false
    error = assert_raises(Corvid::Terminology::ExpansionError) { unknown.expand(unknown_vs) }
    assert_equal :concept_status_unknown, error.reason

    vs["compose"]["inactive"] = nil
    error = assert_raises(Corvid::Terminology::ExpansionError) { @expander.expand(vs) }
    assert_equal :unsupported_compose, error.reason
    assert_match(/inactive/, error.message)
  end

  test "concept display string overrides the code system display" do
    vs = value_set_include(
      "concept" => [ { "code" => "A1", "display" => "Fixture override label" } ],
      "filter" => [ { "property" => "concept", "op" => "is-a", "value" => "A1" } ]
    )
    entry = @expander.expand(vs).dig("expansion", "contains").find { |row| row["code"] == "A1" }
    assert_equal "Fixture override label", entry["display"]

    bare = value_set_include("concept" => [ { "code" => "A1" } ])
    assert_equal "Alpha one", @expander.expand(bare).dig("expansion", "contains", 0, "display")

    bad = value_set_include("concept" => [ { "code" => "A1", "display" => 9 } ])
    error = assert_raises(Corvid::Terminology::ExpansionError) { @expander.expand(bad) }
    assert_equal :unsupported_compose, error.reason
    assert_match(/display/, error.message)
  end

  test "empty include concept filter version and exclude are unsupported" do
    assert_compose_error(value_set("compose" => { "include" => [] }), "include")
    assert_compose_error(value_set_include("concept" => []), "concept")
    assert_compose_error(value_set_include("filter" => []), "filter")
    assert_compose_error(value_set_include("version" => nil, "concept" => [ { "code" => "A1" } ]), "version")
    excluded = value_set_include
    excluded["compose"]["exclude"] = []
    assert_compose_error(excluded, "exclude")

    absent = value_set_include("concept" => [ { "code" => "A1" } ])
    refute absent["compose"].key?("exclude")
    assert_equal [ "A1" ], expansion_codes(@expander.expand(absent))
  end

  test "concept code and filter value are not coerced from numbers" do
    numeric_code = value_set_include("concept" => [ { "code" => 404 } ])
    error = assert_raises(Corvid::Terminology::ExpansionError) { @expander.expand(numeric_code) }
    assert_includes [ :unknown_code, :unsupported_compose ], error.reason

    numeric_filter = value_set_include(
      "filter" => [ { "property" => "concept", "op" => "is-a", "value" => 404 } ]
    )
    error = assert_raises(Corvid::Terminology::ExpansionError) { @expander.expand(numeric_filter) }
    assert_includes [ :unknown_code, :unsupported_compose ], error.reason
  end

  test "exclude subtracts by system and code regardless of version" do
    left = code_system(URL, "v1", [ concept("SHARED", "Shared left", "active"), concept("KEEP", "Keep", "active") ])
    right = code_system(URL, "v2", [ concept("SHARED", "Shared right", "active") ])
    other = code_system("http://example.org/fhir/CodeSystem/other", "v1", [ concept("SHARED", "Other system", "active") ])
    registry = Corvid::Terminology::Registry.new
    registry.register(left)
    registry.register(right)
    registry.register(other)
    expander = Corvid::Terminology::Expander.new(registry: registry)
    vs = {
      "resourceType" => "ValueSet",
      "compose" => {
        "include" => [
          { "system" => URL, "version" => "v1" },
          { "system" => "http://example.org/fhir/CodeSystem/other", "version" => "v1" }
        ],
        "exclude" => [
          { "system" => URL, "version" => "v2", "concept" => [ { "code" => "SHARED" } ] }
        ]
      }
    }
    codes = expander.expand(vs).dig("expansion", "contains").map { |row| [ row["system"], row["code"] ] }
    refute_includes codes, [ URL, "SHARED" ]
    assert_includes codes, [ URL, "KEEP" ]
    assert_includes codes, [ "http://example.org/fhir/CodeSystem/other", "SHARED" ]
  end

  test "a huge offset returns an empty page and never raises RangeError" do
    vs = value_set_include
    result = @expander.expand(vs, offset: 2**70, count: 1)
    assert_equal 4, result.dig("expansion", "total")
    assert_equal [], result.dig("expansion", "contains")

    unbounded = @expander.expand(vs, offset: 2**70)
    assert_equal 4, unbounded.dig("expansion", "total")
    assert_equal [], unbounded.dig("expansion", "contains")
  end

  test "invalid UTF-8 filter or identifier input is invalid_parameter" do
    bad_filter = "caf\xE9".dup.force_encoding(Encoding::UTF_8)
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @expander.expand(value_set_include, filter: bad_filter)
    end
    assert_equal :invalid_parameter, error.reason
    assert_match(/filter/, error.message)

    vs = value_set_include("concept" => [ { "code" => "A1" } ])
    vs["url"] = "http://example.org/fhir/ValueSet/\xFF".dup.force_encoding(Encoding::UTF_8)
    error = assert_raises(Corvid::Terminology::ExpansionError) { @expander.expand(vs) }
    assert_equal :invalid_parameter, error.reason
  end

  test "blank text filter is the same expansion as no filter" do
    vs = value_set_include
    omitted = @expander.expand(vs)

    [ "", "   ", " \t\n ", "\u00A0" ].each do |filter|
      result = @expander.expand(vs, filter: filter)
      assert_nil expansion_parameter(result, "filter"), "filter #{filter.inspect} should be omitted"
      assert_equal omitted.dig("expansion", "identifier"), result.dig("expansion", "identifier")
      assert_equal expansion_codes(omitted), expansion_codes(result)
    end

    kept = @expander.expand(vs, filter: "alpha")
    assert_equal "alpha", expansion_parameter(kept, "filter")["valueString"]
    refute_equal omitted.dig("expansion", "identifier"), kept.dig("expansion", "identifier")
    assert_equal [ "A1" ], expansion_codes(kept)
  end

  test "expansion identifier ignores paging and includes value set url and version" do
    vs = value_set_include("concept" => [ { "code" => "A1" }, { "code" => "B1" } ]).merge(
      "url" => "http://example.org/fhir/ValueSet/hardening",
      "version" => "fixture-1"
    )
    first = @expander.expand(vs, count: 1, offset: 0)
    second = @expander.expand(vs, count: 1, offset: 1)
    assert_equal first.dig("expansion", "identifier"), second.dig("expansion", "identifier")
    again = @expander.expand(vs, count: 1, offset: 0)
    assert_equal first.dig("expansion", "identifier"), again.dig("expansion", "identifier")

    other_url = @expander.expand(vs.merge("url" => "http://example.org/fhir/ValueSet/other"))
    refute_equal first.dig("expansion", "identifier"), other_url.dig("expansion", "identifier")
    other_version = @expander.expand(vs.merge("version" => "fixture-2"))
    refute_equal first.dig("expansion", "identifier"), other_version.dig("expansion", "identifier")
  end

  test "mutating expansion contains does not affect a later identical expansion" do
    alias_url = "http://example.org/fhir/CodeSystem/expansion-alias"
    concepts = [
      {
        "code" => "D1",
        "display" => +"Original display",
        "property" => [ { "code" => "status", "valueCode" => "active" } ],
        "designation" => [ { "language" => "en", "value" => +"Alias one" } ]
      }
    ]
    registry = Corvid::Terminology::Registry.new
    registry.register(code_system(alias_url, VERSION, concepts))
    expander = Corvid::Terminology::Expander.new(registry: registry)
    vs = include_for(alias_url, VERSION, "concept" => [ { "code" => "D1" } ])
    options = { filter: "Original", include_designations: true }

    first = expander.expand(vs, **options)
    row = first.dig("expansion", "contains", 0)
    original_designations = row["designation"].map(&:dup)
    identifier = first.dig("expansion", "identifier")
    total = first.dig("expansion", "total")

    begin
      row["display"].replace("Mutated display")
    rescue FrozenError
    end

    begin
      row["designation"] << { "language" => "de", "value" => "Extra alias" }
    rescue FrozenError
    end

    begin
      row["designation"][0]["value"] = "Mutated alias"
    rescue FrozenError
    end

    second = expander.expand(vs, **options)
    assert_equal total, second.dig("expansion", "total"), "second expansion total must match after mutation"
    row2 = second.dig("expansion", "contains", 0)
    assert_equal "Original display", row2["display"]
    assert_equal [ { "language" => "en", "value" => "Alias one" } ], original_designations
    assert_equal original_designations, row2["designation"]
    assert_equal identifier, second.dig("expansion", "identifier")
    assert_equal total, second.dig("expansion", "total")
  end

  test "unknown concept status is marked when active_only is false" do
    expander = registry_for(code_system(
      "http://example.org/fhir/CodeSystem/mixed-status",
      "1",
      [
        { "code" => "UNK-1", "display" => "No status" },
        concept("ACTIVE-1", "Active concept", "active")
      ]
    ))
    result = expander.expand(include_for("http://example.org/fhir/CodeSystem/mixed-status", "1"), active_only: false)
    unknown = result.dig("expansion", "contains").find { |row| row["code"] == "UNK-1" }
    active = result.dig("expansion", "contains").find { |row| row["code"] == "ACTIVE-1" }
    assert_equal [
      { "url" => "urn:corvid:terminology:concept-status-unknown", "valueBoolean" => true }
    ], unknown["extension"]
    refute unknown.key?("inactive")
    refute active.key?("extension")
  end

  private

  def concept(code, display, status, children = [])
    raw = {
      "code" => code,
      "display" => display,
      "property" => [ { "code" => "status", "valueCode" => status } ]
    }
    raw["concept"] = children.map { |child| concept(child, child, "active") } if children.any?
    raw
  end

  def code_system(url, version, concepts)
    Corvid::Terminology::CodeSystem.from_fhir(
      "url" => url,
      "version" => version,
      "content" => "complete",
      "hierarchyMeaning" => "is-a",
      "concept" => concepts
    )
  end

  def registry_for(system)
    registry = Corvid::Terminology::Registry.new
    registry.register(system)
    Corvid::Terminology::Expander.new(registry: registry)
  end

  def value_set(extra = {})
    { "resourceType" => "ValueSet" }.merge(extra)
  end

  def include_for(system, version, clause = {})
    {
      "resourceType" => "ValueSet",
      "compose" => { "include" => [ { "system" => system, "version" => version }.merge(clause) ] }
    }
  end

  def value_set_include(clause = {})
    include_for(URL, VERSION, clause)
  end

  def compose_value_set(compose_extra)
    vs = value_set_include("concept" => [ { "code" => "A1" } ])
    vs["compose"] = vs["compose"].merge(compose_extra)
    vs
  end

  def assert_unsupported_key(vs, key)
    error = assert_raises(Corvid::Terminology::ExpansionError) { @expander.expand(vs) }
    assert_equal :unsupported_compose, error.reason
    assert_includes error.message, key
  end

  def assert_compose_error(vs, key)
    assert_unsupported_key(vs, key)
  end

  def expansion_codes(value_set)
    value_set.dig("expansion", "contains").map { |row| row["code"] }
  end

  def expansion_parameter(value_set, name)
    value_set.dig("expansion", "parameter").find { |param| param["name"] == name }
  end
end
