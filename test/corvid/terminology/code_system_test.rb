# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::CodeSystemTest < ActiveSupport::TestCase
  FIXTURES = File.expand_path("../../fixtures/terminology", __dir__)

  def snomed_hash
    @snomed_hash ||= JSON.parse(File.read(File.join(FIXTURES, "snomed_fixture.json")))
  end

  test "from_fhir builds url version and concepts from fixture" do
    cs = Corvid::Terminology::CodeSystem.from_fhir(snomed_hash)

    assert_equal "http://snomed.info/sct", cs.url
    assert_equal "http://snomed.info/sct/900000000000207008/version/20250101", cs.version
    assert_equal "Diabetes mellitus", cs.concept("73211009").display
    assert cs.concept("44054006")
    assert cs.concept("271737000")
    assert_equal snomed_hash["concept"].size, cs.concepts.size
  end

  test "from_fhir raises ExpansionError code_system_version_missing when version blank" do
    hash = snomed_hash.merge("version" => "")
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      Corvid::Terminology::CodeSystem.from_fhir(hash)
    end
    assert_equal :code_system_version_missing, error.reason
  end

  test "from_fhir raises ArgumentError when url blank" do
    hash = snomed_hash.merge("url" => nil)
    assert_raises(ArgumentError) { Corvid::Terminology::CodeSystem.from_fhir(hash) }
  end

  test "concept active when status property is active" do
    cs = Corvid::Terminology::CodeSystem.from_fhir(snomed_hash)
    assert_equal true, cs.concept("73211009").active
  end

  test "concept inactive when status is retired inactive or deprecated" do
    %w[retired inactive deprecated].each do |status|
      cs = build_flat_code_system("CS-#{status}", "1.0", [
        { "code" => "X1", "display" => "X", "property" => [ { "code" => "status", "valueCode" => status } ] }
      ])
      assert_equal false, cs.concept("X1").active, "expected inactive for status #{status}"
    end
  end

  test "concept active derived from inactive boolean property" do
    cs = build_flat_code_system("http://example.org/cs-inactive-bool", "1", [
      { "code" => "Y1", "display" => "Y", "property" => [ { "code" => "inactive", "valueBoolean" => true } ] },
      { "code" => "Y2", "display" => "Z", "property" => [ { "code" => "inactive", "valueBoolean" => false } ] }
    ])
    assert_equal false, cs.concept("Y1").active
    assert_equal true, cs.concept("Y2").active
  end

  test "concept active is nil when status unknown" do
    cs = build_flat_code_system("http://example.org/cs-unknown", "1", [
      { "code" => "U1", "display" => "Unknown status concept" }
    ])
    assert_nil cs.concept("U1").active
  end

  test "designations preserved on concept" do
    cs = Corvid::Terminology::CodeSystem.from_fhir(snomed_hash)
    designations = cs.concept("44054006").designations
    assert_equal 1, designations.size
    assert_equal "en", designations.first["language"]
    assert_equal "Type II diabetes mellitus", designations.first["value"]
  end

  test "parent property adds hierarchy edge alongside nested concept" do
    hash = {
      "url" => "http://example.org/cs-parent-prop",
      "version" => "1",
      "content" => "complete",
      "hierarchyMeaning" => "is-a",
      "concept" => [
        { "code" => "P", "display" => "Parent", "property" => [ { "code" => "status", "valueCode" => "active" } ] },
        {
          "code" => "C",
          "display" => "Child",
          "property" => [
            { "code" => "status", "valueCode" => "active" },
            { "code" => "parent", "valueCode" => "P" }
          ]
        }
      ]
    }
    cs = Corvid::Terminology::CodeSystem.from_fhir(hash)
    descendants = cs.descendants_of("P")
    assert_includes descendants, "C"
    refute_includes descendants, "P"
  end

  test "descendants_of returns transitive descendants excluding root code" do
    cs = Corvid::Terminology::CodeSystem.from_fhir(snomed_hash)
    descendants = cs.descendants_of("73211009")
    assert_equal %w[44054006 46635009], descendants.sort
    refute_includes descendants, "73211009"
    refute_includes descendants, "271737000"
  end

  test "concept returns nil for unknown code" do
    cs = Corvid::Terminology::CodeSystem.from_fhir(snomed_hash)
    assert_nil cs.concept("99999999")
  end

  private

  def build_flat_code_system(url, version, concepts)
    Corvid::Terminology::CodeSystem.from_fhir(
      "url" => url,
      "version" => version,
      "content" => "complete",
      "hierarchyMeaning" => "is-a",
      "concept" => concepts
    )
  end
end
