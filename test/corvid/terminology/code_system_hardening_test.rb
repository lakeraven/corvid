# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::CodeSystemHardeningTest < ActiveSupport::TestCase
  test "duplicate concept codes are rejected and the message names the code" do
    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "DUP-1", "display" => "First" },
        { "code" => "DUP-1", "display" => "Second" }
      ])
    end
    assert_match(/DUP-1/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "OUTER", "display" => "Outer", "concept" => [ { "code" => "OUTER", "display" => "Nested" } ] }
      ])
    end
    assert_match(/OUTER/, error.message)
  end

  test "concept must be an array of objects with non-empty string codes" do
    error = assert_raises(ArgumentError) do
      system_with({ "code" => "A1", "display" => "Not an array" })
    end
    assert_match(/concept/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([ "PLAIN" ])
    end
    assert_match(/PLAIN/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([ { "code" => 123, "display" => "Numeric" } ])
    end
    assert_match(/123/, error.message)

    assert_raises(ArgumentError) do
      system_with([ { "code" => "", "display" => "Blank" } ])
    end
  end

  test "parent and child properties build edges and reject unknown codes and cycles" do
    coding_parent = system_with([
      { "code" => "P", "display" => "Parent" },
      {
        "code" => "C",
        "display" => "Child",
        "property" => [ { "code" => "parent", "valueCoding" => { "code" => "P" } } ]
      }
    ])
    assert_includes coding_parent.descendants_of("P"), "C"

    value_code_parent = system_with([
      { "code" => "P", "display" => "Parent" },
      {
        "code" => "C",
        "display" => "Child",
        "property" => [ { "code" => "parent", "valueCode" => "P" } ]
      }
    ])
    assert_includes value_code_parent.descendants_of("P"), "C"

    child_code = system_with([
      {
        "code" => "P",
        "display" => "Parent",
        "property" => [ { "code" => "child", "valueCode" => "C" } ]
      },
      { "code" => "C", "display" => "Child" }
    ])
    assert_includes child_code.descendants_of("P"), "C"

    child_coding = system_with([
      {
        "code" => "P",
        "display" => "Parent",
        "property" => [ { "code" => "child", "valueCoding" => { "code" => "C" } } ]
      },
      { "code" => "C", "display" => "Child" }
    ])
    assert_includes child_coding.descendants_of("P"), "C"

    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "C", "display" => "Child", "property" => [ { "code" => "parent", "valueCode" => "MISSING-PARENT" } ] }
      ])
    end
    assert_match(/MISSING-PARENT/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "P", "display" => "Parent", "property" => [ { "code" => "child", "valueCode" => "MISSING-CHILD" } ] }
      ])
    end
    assert_match(/MISSING-CHILD/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "CYCLE-A", "display" => "A", "property" => [ { "code" => "parent", "valueCode" => "CYCLE-B" } ] },
        { "code" => "CYCLE-B", "display" => "B", "property" => [ { "code" => "parent", "valueCode" => "CYCLE-A" } ] }
      ])
    end
    assert_match(/CYCLE-A|CYCLE-B/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "SELF-1", "display" => "Self", "property" => [ { "code" => "parent", "valueCode" => "SELF-1" } ] }
      ])
    end
    assert_match(/SELF-1/, error.message)
  end

  test "property must be an array of objects so a parent edge is not dropped" do
    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "P", "display" => "Parent" },
        {
          "code" => "C",
          "display" => "Child",
          "property" => { "code" => "parent", "valueCode" => "P" }
        }
      ])
    end
    assert_match(/property/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([
        {
          "code" => "P",
          "display" => "Parent",
          "property" => [ "not-an-object", { "code" => "child", "valueCode" => "C" } ]
        },
        { "code" => "C", "display" => "Child" }
      ])
    end
    assert_match(/property/, error.message)
  end

  test "contradictory status properties are unknown" do
    two_status = system_with([
      {
        "code" => "D1",
        "display" => "Two status values",
        "property" => [
          { "code" => "status", "valueCode" => "active" },
          { "code" => "status", "valueCode" => "active" }
        ]
      }
    ])
    assert_nil two_status.concept("D1").active

    two_inactive = system_with([
      {
        "code" => "D2",
        "display" => "Two inactive values",
        "property" => [
          { "code" => "inactive", "valueBoolean" => true },
          { "code" => "inactive", "valueBoolean" => true }
        ]
      }
    ])
    assert_nil two_inactive.concept("D2").active

    disagree = system_with([
      {
        "code" => "D3",
        "display" => "Status and inactive disagree",
        "property" => [
          { "code" => "status", "valueCode" => "active" },
          { "code" => "inactive", "valueBoolean" => true }
        ]
      }
    ])
    assert_nil disagree.concept("D3").active

    agree = system_with([
      {
        "code" => "D4",
        "display" => "Status and inactive agree",
        "property" => [
          { "code" => "status", "valueCode" => "retired" },
          { "code" => "inactive", "valueBoolean" => true }
        ]
      }
    ])
    assert_equal false, agree.concept("D4").active
  end

  private

  def system_with(concepts)
    Corvid::Terminology::CodeSystem.from_fhir(
      "url" => "http://example.org/fhir/CodeSystem/hardening",
      "version" => "1",
      "concept" => concepts
    )
  end
end

class Corvid::Terminology::RegistryHardeningTest < ActiveSupport::TestCase
  test "resolve of an unknown url does not add registry keys" do
    registry = Corvid::Terminology::Registry.new
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      registry.resolve("http://example.org/fhir/CodeSystem/not-registered")
    end
    assert_equal :unknown_code_system, error.reason
    assert_empty registry.instance_variable_get(:@by_url)

    system = Corvid::Terminology::CodeSystem.from_fhir(
      "url" => "http://example.org/fhir/CodeSystem/later",
      "version" => "1",
      "concept" => [ { "code" => "A1", "display" => "Later" } ]
    )
    registry.register(system)
    assert_same system, registry.resolve("http://example.org/fhir/CodeSystem/later")
    assert_equal [ "http://example.org/fhir/CodeSystem/later" ], registry.instance_variable_get(:@by_url).keys
  end
end
