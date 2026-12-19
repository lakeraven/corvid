# frozen_string_literal: true

require "test_helper"

# Build-seat tests for #438 behaviour the brief pins beyond the spec files:
# strict import typing, top-level value[x], defect precedence, immutability.
class Corvid::UsCoreTribalAffiliationStrictnessTest < ActiveSupport::TestCase
  TRIBE_SYSTEM = "https://terminology.example.org/CodeSystem/synthetic-tribe"
  COMMUNITY_SYSTEM = "https://terminology.example.org/CodeSystem/synthetic-community"

  def svc
    Corvid::UsCoreTribalAffiliation
  end

  def patient(*extensions)
    { "resourceType" => "Patient", "id" => "pt-synthetic-strict", "extension" => extensions }
  end

  def tribal_sub(coding = { "system" => TRIBE_SYSTEM, "code" => "SYN-T01" })
    { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ coding ] } }
  end

  def record_with_community
    svc::Record.new(
      affiliations: [ svc::Affiliation.new(tribe: svc::Coding.new(system: TRIBE_SYSTEM, code: "SYN-T01"), enrolled: true) ],
      community: svc::Coding.new(system: COMMUNITY_SYSTEM, code: "SYN-C01")
    )
  end

  test "apply replaces prior tribal and community extensions in place of none and keeps others first" do
    other = { "url" => "https://example.org/fhir/StructureDefinition/other", "valueString" => "keep" }
    old_us = { "url" => svc::EXTENSION_URL, "extension" => [ tribal_sub ] }
    old_comm = { "url" => svc::COMMUNITY_EXTENSION_URL, "valueCoding" => { "system" => COMMUNITY_SYSTEM, "code" => "OLD-C" } }

    result = svc.apply(patient(other, old_us, old_comm), record_with_community)

    assert_equal [ other ] + svc.to_extensions(record_with_community), result["extension"]
  end

  test "apply with community nil removes a prior community extension" do
    old_comm = { "url" => svc::COMMUNITY_EXTENSION_URL, "valueCoding" => { "system" => COMMUNITY_SYSTEM, "code" => "OLD-C" } }
    rec = svc::Record.new(affiliations: record_with_community.affiliations, community: nil)

    urls = svc.apply(patient(old_comm), rec)["extension"].map { |e| e["url"] }

    assert_equal [ svc::EXTENSION_URL ], urls
  end

  test "apply output shares no mutable object with the input patient" do
    other = { "url" => "https://example.org/fhir/StructureDefinition/other", "valueString" => +"keep" }
    input = patient(other)
    result = svc.apply(input, record_with_community)

    result["extension"][0]["valueString"] << "-changed"
    assert_equal "keep", input["extension"][0]["valueString"]
  end

  test "to_extensions output cannot change the record" do
    rec = record_with_community
    ext = svc.to_extensions(rec).first
    code = ext["extension"][0]["valueCodeableConcept"]["coding"][0]["code"]
    assert_predicate code, :frozen?
    ext["extension"].clear
    assert_equal 2, svc.to_extensions(rec).first["extension"].size
  end

  test "top-level value[x] on a US Core extension is unexpected_sub_extension" do
    ext = { "url" => svc::EXTENSION_URL, "valueString" => "x", "extension" => [ tribal_sub ] }
    import = svc.from_patient(patient(ext))
    assert_empty import.record.affiliations
    assert_equal :unexpected_sub_extension, import.issues.sole.kind
  end

  test "top-level value[x] wins over a missing extension array" do
    ext = { "url" => svc::EXTENSION_URL, "valueBoolean" => true }
    assert_equal :unexpected_sub_extension, svc.from_patient(patient(ext)).issues.sole.kind
  end

  test "unexpected sub-extension wins over a bad tribalAffiliation and bad isEnrolled" do
    ext = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        tribal_sub({ "system" => TRIBE_SYSTEM, "code" => "" }),
        { "url" => "isEnrolled", "valueBoolean" => "yes" },
        { "url" => "extraField", "valueString" => "surprise" }
      ]
    }
    assert_equal :unexpected_sub_extension, svc.from_patient(patient(ext)).issues.sole.kind
  end

  test "bad tribalAffiliation wins over bad isEnrolled" do
    ext = {
      "url" => svc::EXTENSION_URL,
      "extension" => [ tribal_sub({ "system" => TRIBE_SYSTEM }), { "url" => "isEnrolled", "valueBoolean" => 1 } ]
    }
    assert_equal :invalid_tribal_affiliation, svc.from_patient(patient(ext)).issues.sole.kind
  end

  test "non-String or null display is a defect on tribe and community" do
    [ 1, nil, [ "x" ] ].each do |display|
      tribe_ext = { "url" => svc::EXTENSION_URL, "extension" => [ tribal_sub({ "system" => TRIBE_SYSTEM, "code" => "SYN-T01", "display" => display }) ] }
      comm_ext = { "url" => svc::COMMUNITY_EXTENSION_URL, "valueCoding" => { "system" => COMMUNITY_SYSTEM, "code" => "SYN-C01", "display" => display } }
      import = svc.from_patient(patient(tribe_ext, comm_ext))
      assert_equal %i[invalid_tribal_affiliation invalid_community], import.issues.map(&:kind), "display=#{display.inspect}"
      assert_empty import.record.affiliations
      assert_nil import.record.community
    end
  end

  test "non-String system or code is a defect, never coerced" do
    [ { "system" => TRIBE_SYSTEM, "code" => 101 }, { "system" => nil, "code" => "SYN-T01" }, { "code" => "SYN-T01" } ].each do |coding|
      ext = { "url" => svc::EXTENSION_URL, "extension" => [ tribal_sub(coding) ] }
      assert_equal :invalid_tribal_affiliation, svc.from_patient(patient(ext)).issues.sole.kind, coding.inspect
    end
  end

  test "content the record cannot hold is reported, not dropped" do
    with_text = { "url" => svc::EXTENSION_URL, "extension" => [
      { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T01" } ], "text" => "free text" } }
    ] }
    with_version = { "url" => svc::EXTENSION_URL, "extension" => [ tribal_sub({ "system" => TRIBE_SYSTEM, "code" => "SYN-T01", "version" => "9" }) ] }
    [ with_text, with_version ].each do |ext|
      assert_equal :invalid_tribal_affiliation, svc.from_patient(patient(ext)).issues.sole.kind
    end
  end

  test "a missing isEnrolled imports as nil, never false" do
    ext = { "url" => svc::EXTENSION_URL, "extension" => [ tribal_sub ] }
    aff = svc.from_patient(patient(ext)).record.affiliations.sole
    assert_nil aff.enrolled
  end

  test "a defective extension does not stop the valid ones mapping" do
    good = { "url" => svc::EXTENSION_URL, "extension" => [ tribal_sub ] }
    bad = { "url" => svc::EXTENSION_URL, "extension" => [ { "url" => "isEnrolled", "valueBoolean" => true } ] }
    import = svc.from_patient(patient(bad, good))
    assert_equal [ "SYN-T01" ], import.record.affiliations.map { |a| a.tribe.code }
    assert_equal [ :missing_tribal_affiliation ], import.issues.map(&:kind)
    refute_predicate import, :clean?
  end

  test "issue raw is a frozen copy of the extension" do
    ext = { "url" => svc::EXTENSION_URL, "extension" => [] }
    issue = svc.from_patient(patient(ext)).issues.sole
    assert_not_same ext, issue.raw
    assert_predicate issue.raw, :frozen?
  end

  test "Coding keeps an empty display String and freezes its copies" do
    system = +"sys"
    coding = svc::Coding.new(system: system, code: "c", display: "")
    assert_equal "", coding.display
    system << "-changed"
    assert_equal "sys", coding.system
    assert_predicate coding.system, :frozen?
  end

  test "code set copies and freezes codes" do
    codes = { "SYN-T01" => :active }
    set = Corvid::TribalAffiliationCodeSet.new(system: TRIBE_SYSTEM, version: "1", codes: codes)
    codes["SYN-T02"] = :active
    assert_predicate set.codes, :frozen?
    assert_equal [ "SYN-T01" ], set.codes.keys
  end

  test "code set status refuses a non-Coding" do
    set = Corvid::TribalAffiliationCodeSet.new(system: TRIBE_SYSTEM, version: "1", codes: {})
    assert_raises(ArgumentError) { set.status({ "system" => TRIBE_SYSTEM, "code" => "SYN-T01" }) }
  end

  test "reconcile with a community code set passed as the tribe set flags wrong_system" do
    community_set = Corvid::TribalAffiliationCodeSet.new(system: COMMUNITY_SYSTEM, version: "1", codes: { "SYN-C01" => :active })
    flags = svc.reconcile(record_with_community, tribe_code_set: community_set, community_code_set: community_set).flags
    assert_equal [ [ :tribe, 0, :wrong_system ] ], flags.map { |f| [ f.field, f.index, f.status ] }
  end
end
