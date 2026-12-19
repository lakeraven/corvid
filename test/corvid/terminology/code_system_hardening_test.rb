# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::CodeSystemHardeningTest < ActiveSupport::TestCase
  PARENT_URI = "http://hl7.org/fhir/concept-properties#parent"
  CHILD_URI = "http://hl7.org/fhir/concept-properties#child"
  STATUS_URI = "http://hl7.org/fhir/concept-properties#status"
  INACTIVE_URI = "http://hl7.org/fhir/concept-properties#inactive"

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

  test "reserved property codes with a nonstandard uri are rejected by name" do
    {
      "parent" => "urn:example:billing-parent",
      "child" => "urn:example:group-b",
      "status" => "urn:example:group-c",
      "inactive" => "urn:example:group-d"
    }.each do |code, uri|
      error = assert_raises(ArgumentError) do
        declared_system([ { "code" => "P", "display" => "P" } ], "property" => [ property_declaration(code, uri) ])
      end
      assert_includes error.message, "property #{code}"
      assert_includes error.message, uri
    end
  end

  test "a standard property uri with another code is rejected by name" do
    {
      "subsumedBy" => PARENT_URI,
      "narrower" => CHILD_URI,
      "workflowStatus" => STATUS_URI,
      "retiredFlag" => INACTIVE_URI
    }.each do |code, uri|
      error = assert_raises(ArgumentError) do
        declared_system([ { "code" => "P", "display" => "P" } ], "property" => [ property_declaration(code, uri) ])
      end
      assert_includes error.message, "property #{code}"
      assert_includes error.message, uri
    end
  end

  test "code system property must be an array of objects with string codes" do
    concepts = [ { "code" => "P", "display" => "P" } ]

    error = assert_raises(ArgumentError) do
      declared_system(concepts, "property" => { "code" => "parent", "uri" => PARENT_URI })
    end
    assert_includes error.message, "property"

    error = assert_raises(ArgumentError) do
      declared_system(concepts, "property" => nil)
    end
    assert_includes error.message, "property"

    error = assert_raises(ArgumentError) do
      declared_system(concepts, "property" => [ "parent" ])
    end
    assert_includes error.message, "property"

    error = assert_raises(ArgumentError) do
      declared_system(concepts, "property" => [ { "code" => 12, "uri" => PARENT_URI } ])
    end
    assert_includes error.message, "12"

    error = assert_raises(ArgumentError) do
      declared_system(concepts, "property" => [ { "uri" => PARENT_URI } ])
    end
    assert_includes error.message, "nil"
  end

  test "aliased hierarchy properties fail at load" do
    error = assert_raises(ArgumentError) do
      declared_system(
        [
          { "code" => "P", "display" => "P" },
          {
            "code" => "Q",
            "display" => "Q",
            "property" => [ { "code" => "subsumedBy", "valueCode" => "P" } ]
          },
          {
            "code" => "R",
            "display" => "R",
            "property" => [ { "code" => "parent", "valueCode" => "P" } ]
          }
        ],
        "property" => [
          property_declaration("subsumedBy", PARENT_URI),
          property_declaration("parent", "urn:example:billing-parent")
        ]
      )
    end
    assert_match(/property subsumedBy|property parent|billing-parent/, error.message)
  end

  test "hierarchy valueCoding rejects a foreign system or version and accepts matching ones" do
    foreign_system = "http://example.org/fhir/CodeSystem/other"
    cs_url = "http://example.org/fhir/CodeSystem/hardening"
    cs_version = "1"

    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "P", "display" => "Parent" },
        {
          "code" => "C",
          "display" => "Child",
          "property" => [
            { "code" => "parent", "valueCoding" => { "system" => foreign_system, "code" => "P" } }
          ]
        }
      ])
    end
    assert_match(/#{Regexp.escape(foreign_system)}/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "P", "display" => "Parent" },
        {
          "code" => "C",
          "display" => "Child",
          "property" => [
            {
              "code" => "parent",
              "valueCoding" => { "system" => cs_url, "version" => "2", "code" => "P" }
            }
          ]
        }
      ])
    end
    assert_match(/2/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([
        { "code" => "P", "display" => "Parent" },
        {
          "code" => "C",
          "display" => "Child",
          "property" => [
            { "code" => "parent", "valueCoding" => { "system" => 99, "code" => "P" } }
          ]
        }
      ])
    end
    assert_match(/99/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([
        {
          "code" => "P",
          "display" => "Parent",
          "property" => [
            { "code" => "child", "valueCoding" => { "system" => foreign_system, "code" => "C" } }
          ]
        },
        { "code" => "C", "display" => "Child" }
      ])
    end
    assert_match(/#{Regexp.escape(foreign_system)}/, error.message)

    error = assert_raises(ArgumentError) do
      system_with([
        {
          "code" => "P",
          "display" => "Parent",
          "property" => [
            {
              "code" => "child",
              "valueCoding" => { "system" => cs_url, "version" => "9", "code" => "C" }
            }
          ]
        },
        { "code" => "C", "display" => "Child" }
      ])
    end
    assert_match(/9/, error.message)

    matching_parent = system_with([
      { "code" => "P", "display" => "Parent" },
      {
        "code" => "C",
        "display" => "Child",
        "property" => [
          {
            "code" => "parent",
            "valueCoding" => { "system" => cs_url, "version" => cs_version, "code" => "P" }
          }
        ]
      }
    ])
    assert_includes matching_parent.descendants_of("P"), "C"

    matching_child = system_with([
      {
        "code" => "P",
        "display" => "Parent",
        "property" => [
          {
            "code" => "child",
            "valueCoding" => { "system" => cs_url, "version" => cs_version, "code" => "C" }
          }
        ]
      },
      { "code" => "C", "display" => "Child" }
    ])
    assert_includes matching_child.descendants_of("P"), "C"
  end

  test "absent and matching property declarations still load hierarchy" do
    concepts = [
      { "code" => "P", "display" => "P" },
      { "code" => "R", "display" => "R", "property" => [ { "code" => "parent", "valueCode" => "P" } ] }
    ]
    assert_includes declared_system(concepts).descendants_of("P"), "R"

    empty = declared_system([ { "code" => "P", "display" => "P" } ], "property" => [])
    assert_equal "P", empty.concept("P").code

    matching = declared_system(
      concepts,
      "property" => [
        property_declaration("parent", PARENT_URI),
        property_declaration("child", CHILD_URI),
        property_declaration("status", STATUS_URI),
        property_declaration("inactive", INACTIVE_URI, "boolean"),
        { "code" => "billingGroup", "uri" => "urn:example:billing-group", "type" => "code" }
      ]
    )
    assert_includes matching.descendants_of("P"), "R"

    omitted_uri = declared_system(concepts, "property" => [ { "code" => "parent", "type" => "code" } ])
    assert_includes omitted_uri.descendants_of("P"), "R"

    nil_uri = declared_system(concepts, "property" => [ { "code" => "parent", "uri" => nil, "type" => "code" } ])
    assert_includes nil_uri.descendants_of("P"), "R"
  end

  private

  def system_with(concepts)
    Corvid::Terminology::CodeSystem.from_fhir(
      "url" => "http://example.org/fhir/CodeSystem/hardening",
      "version" => "1",
      "concept" => concepts
    )
  end

  def declared_system(concepts, extra = {})
    Corvid::Terminology::CodeSystem.from_fhir(
      {
        "url" => "http://example.org/fhir/CodeSystem/hardening",
        "version" => "1",
        "content" => "complete",
        "hierarchyMeaning" => "is-a",
        "concept" => concepts
      }.merge(extra)
    )
  end

  def property_declaration(code, uri, type = "code")
    { "code" => code, "uri" => uri, "type" => type }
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
