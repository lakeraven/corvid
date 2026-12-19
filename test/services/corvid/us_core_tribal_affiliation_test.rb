# frozen_string_literal: true

require "test_helper"

class Corvid::UsCoreTribalAffiliationTest < ActiveSupport::TestCase
  TRIBE_SYSTEM = "https://terminology.example.org/CodeSystem/synthetic-tribe"
  COMMUNITY_SYSTEM = "https://terminology.example.org/CodeSystem/synthetic-community"
  OTHER_EXTENSION_URL = "https://example.org/fhir/StructureDefinition/other"

  module Helpers
    def svc
      Corvid::UsCoreTribalAffiliation
    end

    def tribe_coding(code: "SYN-T01", display: "Synthetic Tribe One")
      svc::Coding.new(system: TRIBE_SYSTEM, code: code, display: display)
    end

    def community_coding(code: "SYN-C01", display: "Synthetic Community One")
      svc::Coding.new(system: COMMUNITY_SYSTEM, code: code, display: display)
    end

    def affiliation(tribe: nil, enrolled: true)
      svc::Affiliation.new(tribe: tribe || tribe_coding, enrolled: enrolled)
    end

    def record(affiliations: nil, community: nil)
      affs = affiliations.nil? ? [ affiliation ] : affiliations
      svc::Record.new(affiliations: affs, community: community)
    end

    def patient_hash(**extra)
      { "resourceType" => "Patient", "id" => "pt-synthetic-1" }.merge(extra)
    end

    def round_trip(record, patient: nil)
      base = patient || patient_hash("extension" => [ { "url" => OTHER_EXTENSION_URL, "valueString" => "kept" } ])
      svc.from_patient(svc.apply(base, record))
    end
  end
  include Helpers

  test "constants match US Core tribal affiliation and community extension URLs" do
    assert_equal "http://hl7.org/fhir/us/core/StructureDefinition/us-core-tribal-affiliation",
                 svc::EXTENSION_URL
    assert_equal "https://lakeraven.com/fhir/StructureDefinition/ihs-community",
                 svc::COMMUNITY_EXTENSION_URL
  end

  # --- Coding ---

  test "Coding requires non-blank system and code strings and optional display string" do
    assert_raises(ArgumentError) { svc::Coding.new(system: "", code: "SYN-T01") }
    assert_raises(ArgumentError) { svc::Coding.new(system: TRIBE_SYSTEM, code: "") }
    assert_raises(ArgumentError) { svc::Coding.new(system: TRIBE_SYSTEM, code: "SYN-T01", display: 1) }

    coding = svc::Coding.new(system: "  x  ", code: "  y  ", display: nil)
    assert_equal "  x  ", coding.system
    assert_equal "  y  ", coding.code
    assert_nil coding.display
  end

  test "Coding does not rewrite system code or display" do
    coding = svc::Coding.new(system: "AbC", code: "syn-t01", display: " Mixed Case ")
    assert_equal "AbC", coding.system
    assert_equal "syn-t01", coding.code
    assert_equal " Mixed Case ", coding.display
  end

  test "Coding rejects nil or Symbol system and code" do
    assert_raises(ArgumentError) { svc::Coding.new(system: nil, code: "SYN-T01") }
    assert_raises(ArgumentError) { svc::Coding.new(system: TRIBE_SYSTEM, code: nil) }
    assert_raises(ArgumentError) { svc::Coding.new(system: :tribe, code: "SYN-T01") }
    assert_raises(ArgumentError) { svc::Coding.new(system: TRIBE_SYSTEM, code: :syn_t01) }
  end

  # --- Affiliation ---

  test "Affiliation enrolled must be exactly true false or nil" do
    tribe = tribe_coding
    svc::Affiliation.new(tribe: tribe, enrolled: true)
    svc::Affiliation.new(tribe: tribe, enrolled: false)
    svc::Affiliation.new(tribe: tribe, enrolled: nil)

    assert_raises(ArgumentError) { svc::Affiliation.new(tribe: tribe, enrolled: "true") }
    assert_raises(ArgumentError) { svc::Affiliation.new(tribe: tribe, enrolled: 1) }
  end

  test "Affiliation requires tribe to be a Coding" do
    assert_raises(ArgumentError) { svc::Affiliation.new(tribe: { system: TRIBE_SYSTEM, code: "SYN-T01" }, enrolled: true) }
  end

  # --- Record ---

  test "Record stores affiliations frozen and allows empty affiliations and nil community" do
    rec = record(affiliations: [], community: nil)
    assert_equal [], rec.affiliations
    assert_nil rec.community
    assert_predicate rec.affiliations, :frozen?

    assert_raises(FrozenError) { rec.affiliations << affiliation }
  end

  test "Record rejects bad affiliations and community types" do
    aff = affiliation
    assert_raises(ArgumentError) { svc::Record.new(affiliations: aff, community: nil) }
    assert_raises(ArgumentError) { svc::Record.new(affiliations: [ aff, { tribe: aff.tribe } ], community: nil) }
    assert_raises(ArgumentError) { svc::Record.new(affiliations: [ aff ], community: { system: COMMUNITY_SYSTEM, code: "SYN-C01" }) }
  end

  # --- to_extensions ---

  test "to_extensions emits US Core shape per affiliation then community when present" do
    rec = record(
      affiliations: [
        affiliation(tribe: tribe_coding(code: "SYN-T01"), enrolled: true),
        affiliation(tribe: tribe_coding(code: "SYN-T02", display: nil), enrolled: false)
      ],
      community: community_coding
    )

    exts = svc.to_extensions(rec)
    assert_equal 3, exts.size

    first = exts[0]
    assert_equal svc::EXTENSION_URL, first["url"]
    assert_equal 2, first["extension"].size
    tribal = first["extension"].find { |e| e["url"] == "tribalAffiliation" }
    assert_equal TRIBE_SYSTEM, tribal.dig("valueCodeableConcept", "coding", 0, "system")
    assert_equal "SYN-T01", tribal.dig("valueCodeableConcept", "coding", 0, "code")
    assert_equal "Synthetic Tribe One", tribal.dig("valueCodeableConcept", "coding", 0, "display")
    enrolled_ext = first["extension"].find { |e| e["url"] == "isEnrolled" }
    assert_equal true, enrolled_ext["valueBoolean"]

    second = exts[1]
    tribal2 = second["extension"].find { |e| e["url"] == "tribalAffiliation" }
    refute tribal2.dig("valueCodeableConcept", "coding", 0).key?("display")
    assert_equal false, second["extension"].find { |e| e["url"] == "isEnrolled" }["valueBoolean"]

    community_ext = exts[2]
    assert_equal svc::COMMUNITY_EXTENSION_URL, community_ext["url"]
    assert_equal COMMUNITY_SYSTEM, community_ext.dig("valueCoding", "system")
    assert_equal "SYN-C01", community_ext.dig("valueCoding", "code")
  end

  test "to_extensions omits isEnrolled sub-extension when enrolled is nil" do
    rec = record(affiliations: [ affiliation(enrolled: nil) ], community: nil)
    ext = svc.to_extensions(rec).sole
    assert ext["extension"].none? { |e| e["url"] == "isEnrolled" }
  end

  test "to_extensions returns only affiliation extensions when community absent" do
    rec = record(community: nil)
    assert_equal 1, svc.to_extensions(rec).size
  end

  # --- apply ---

  test "apply requires Patient hash and returns new hash without mutating input" do
    assert_raises(ArgumentError) { svc.apply({}, record) }
    assert_raises(ArgumentError) { svc.apply({ "resourceType" => "Observation" }, record) }

    other_ext = { "url" => OTHER_EXTENSION_URL, "valueString" => "keep" }
    old_us = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "OLD" } ] } },
        { "url" => "isEnrolled", "valueBoolean" => false }
      ]
    }
    old_comm = {
      "url" => svc::COMMUNITY_EXTENSION_URL,
      "valueCoding" => { "system" => COMMUNITY_SYSTEM, "code" => "OLD-C" }
    }
    patient = patient_hash("extension" => [ other_ext, old_us, old_comm ])
    patient_frozen_copy = JSON.parse(JSON.generate(patient))
    rec = record(community: community_coding)

    result = svc.apply(patient, rec)

    assert_not_same patient, result
    assert_equal patient_frozen_copy, patient
    assert_equal [ other_ext ], result["extension"][0, 1]
    assert_equal svc::EXTENSION_URL, result["extension"][1]["url"]
    assert_equal svc::COMMUNITY_EXTENSION_URL, result["extension"][2]["url"]
    assert_equal "SYN-C01", result["extension"][2].dig("valueCoding", "code")
    assert_equal 3, result["extension"].size
  end

  test "apply requires extension to be an Array when present" do
    patient = patient_hash("extension" => { "url" => OTHER_EXTENSION_URL })
    assert_raises(ArgumentError) { svc.apply(patient, record) }
  end

  test "apply on Patient without extension key emits only new tribal affiliation extensions" do
    rec = record
    result = svc.apply(patient_hash, rec)
    exts = result["extension"]
    assert_equal svc.to_extensions(rec), exts
    assert exts.all? { |e| [ svc::EXTENSION_URL, svc::COMMUNITY_EXTENSION_URL ].include?(e["url"]) }
  end

  test "apply empty record removes prior US Core and community extensions from Patient" do
    old_us = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "OLD" } ] } }
      ]
    }
    old_comm = {
      "url" => svc::COMMUNITY_EXTENSION_URL,
      "valueCoding" => { "system" => COMMUNITY_SYSTEM, "code" => "OLD-C" }
    }
    patient = patient_hash("extension" => [ old_us, old_comm ])
    empty = record(affiliations: [], community: nil)

    result = svc.apply(patient, empty)

    urls = (result["extension"] || []).map { |e| e["url"] }
    refute_includes urls, svc::EXTENSION_URL
    refute_includes urls, svc::COMMUNITY_EXTENSION_URL
  end

  # --- from_patient empty ---

  test "from_patient without extension key yields empty record and no issues" do
    import = svc.from_patient(patient_hash)
    assert_equal [], import.record.affiliations
    assert_nil import.record.community
    assert_empty import.issues
  end

  test "from_patient requires Patient hash" do
    assert_raises(ArgumentError) { svc.from_patient("not-a-hash") }
  end

  test "from_patient requires extension to be an Array when present" do
    patient = patient_hash("extension" => { "url" => svc::EXTENSION_URL })
    assert_raises(ArgumentError) { svc.from_patient(patient) }
  end

  test "from_patient reports missing_tribal_affiliation when US Core extension lacks extension array" do
    [ { "url" => svc::EXTENSION_URL }, { "url" => svc::EXTENSION_URL, "extension" => { "url" => "tribalAffiliation" } } ].each do |ext|
      import = svc.from_patient(patient_hash("extension" => [ ext ]))
      assert_empty import.record.affiliations
      assert_nil import.record.community
      assert_equal 1, import.issues.size
      assert_equal :missing_tribal_affiliation, import.issues[0].kind
      assert_equal ext, import.issues[0].raw
    end
  end

  test "from_patient ignores unrecognized extension entries and apply leaves them unchanged" do
    other = { "url" => OTHER_EXTENSION_URL, "valueString" => "kept" }
    patient = patient_hash("extension" => [ other, "not-a-hash" ])
    import = svc.from_patient(patient)
    assert_empty import.issues
    assert_empty import.record.affiliations

    rec = record(community: nil)
    applied = svc.apply(patient, rec)
    assert_equal other, applied["extension"][0]
    assert_equal "not-a-hash", applied["extension"][1]
  end

  # --- import issue kinds ---

  test "from_patient reports missing_tribal_affiliation" do
    ext = { "url" => svc::EXTENSION_URL, "extension" => [ { "url" => "isEnrolled", "valueBoolean" => true } ] }
    import = svc.from_patient(patient_hash("extension" => [ ext ]))
    assert_empty import.record.affiliations
    assert_equal 1, import.issues.size
    assert_equal :missing_tribal_affiliation, import.issues[0].kind
    assert_equal ext, import.issues[0].raw
  end

  test "from_patient reports invalid_tribal_affiliation when coding is not exactly one valid entry" do
    blank_code = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "" } ] } }
      ]
    }
    two_codings = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        {
          "url" => "tribalAffiliation",
          "valueCodeableConcept" => {
            "coding" => [
              { "system" => TRIBE_SYSTEM, "code" => "SYN-T01" },
              { "system" => TRIBE_SYSTEM, "code" => "SYN-T02" }
            ]
          }
        }
      ]
    }
    [ blank_code, two_codings ].each do |ext|
      import = svc.from_patient(patient_hash("extension" => [ ext ]))
      assert_equal :invalid_tribal_affiliation, import.issues.sole.kind
      assert_empty import.record.affiliations
    end
  end

  test "from_patient reports invalid_tribal_affiliation for bad tribalAffiliation shape" do
    ext = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueString" => "not-a-concept" }
      ]
    }
    import = svc.from_patient(patient_hash("extension" => [ ext ]))
    assert_empty import.record.affiliations
    assert_equal :invalid_tribal_affiliation, import.issues.sole.kind
  end

  test "from_patient reports invalid_tribal_affiliation when tribalAffiliation appears twice" do
    ext = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T01" } ] } },
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T02" } ] } }
      ]
    }
    import = svc.from_patient(patient_hash("extension" => [ ext ]))
    assert_equal :invalid_tribal_affiliation, import.issues.sole.kind
  end

  test "from_patient reports invalid_is_enrolled for non-boolean valueBoolean" do
    ext = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T01" } ] } },
        { "url" => "isEnrolled", "valueBoolean" => "true" }
      ]
    }
    import = svc.from_patient(patient_hash("extension" => [ ext ]))
    assert_equal :invalid_is_enrolled, import.issues.sole.kind
    assert_empty import.record.affiliations
  end

  test "from_patient reports invalid_is_enrolled when isEnrolled appears twice" do
    ext = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T01" } ] } },
        { "url" => "isEnrolled", "valueBoolean" => true },
        { "url" => "isEnrolled", "valueBoolean" => false }
      ]
    }
    import = svc.from_patient(patient_hash("extension" => [ ext ]))
    assert_equal :invalid_is_enrolled, import.issues.sole.kind
  end

  test "from_patient reports unexpected_sub_extension" do
    ext = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T01" } ] } },
        { "url" => "extraField", "valueString" => "surprise" }
      ]
    }
    import = svc.from_patient(patient_hash("extension" => [ ext ]))
    assert_equal :unexpected_sub_extension, import.issues.sole.kind
  end

  test "from_patient reports invalid_community" do
    ext = { "url" => svc::COMMUNITY_EXTENSION_URL, "valueString" => "no-coding" }
    import = svc.from_patient(patient_hash("extension" => [ ext ]))
    assert_nil import.record.community
    assert_equal :invalid_community, import.issues.sole.kind
  end

  test "from_patient reports duplicate_community for each extension and maps none" do
    c1 = { "url" => svc::COMMUNITY_EXTENSION_URL, "valueCoding" => { "system" => COMMUNITY_SYSTEM, "code" => "SYN-C01" } }
    c2 = { "url" => svc::COMMUNITY_EXTENSION_URL, "valueCoding" => { "system" => COMMUNITY_SYSTEM, "code" => "SYN-C02" } }
    import = svc.from_patient(patient_hash("extension" => [ c1, c2 ]))
    assert_nil import.record.community
    assert_equal 2, import.issues.size
    assert import.issues.all? { |i| i.kind == :duplicate_community }
    assert_equal [ c1, c2 ], import.issues.map(&:raw)
  end

  test "from_patient maps multiple US Core extensions to affiliations in order" do
    ext1 = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T01" } ] } }
      ]
    }
    ext2 = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T02" } ] } },
        { "url" => "isEnrolled", "valueBoolean" => false }
      ]
    }
    import = svc.from_patient(patient_hash("extension" => [ ext1, ext2 ]))
    assert_empty import.issues
    assert_equal %w[SYN-T01 SYN-T02], import.record.affiliations.map { |a| a.tribe.code }
    assert_nil import.record.affiliations[0].enrolled
    assert_equal false, import.record.affiliations[1].enrolled
  end

  test "from_patient maps valid US Core and community extensions into record" do
    ext = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T01", "display" => "Synthetic Tribe One" } ] } },
        { "url" => "isEnrolled", "valueBoolean" => true }
      ]
    }
    comm = { "url" => svc::COMMUNITY_EXTENSION_URL, "valueCoding" => { "system" => COMMUNITY_SYSTEM, "code" => "SYN-C01" } }
    import = svc.from_patient(patient_hash("extension" => [ ext, comm ]))
    assert_empty import.issues
    assert_equal 1, import.record.affiliations.size
    assert_equal "SYN-T01", import.record.affiliations[0].tribe.code
    assert_equal true, import.record.affiliations[0].enrolled
    assert_equal "SYN-C01", import.record.community.code
  end

  test "defective extension is never half-mapped into record" do
    bad = {
      "url" => svc::EXTENSION_URL,
      "extension" => [
        { "url" => "tribalAffiliation", "valueCodeableConcept" => { "coding" => [] } }
      ]
    }
    import = svc.from_patient(patient_hash("extension" => [ bad ]))
    assert_empty import.record.affiliations
    assert_equal 1, import.issues.size
  end

  # --- round-trip law ---

  test "round-trip preserves record for enrolled true false and nil" do
    [ true, false, nil ].each do |enrolled|
      rec = record(affiliations: [ affiliation(enrolled: enrolled) ], community: community_coding)
      import = round_trip(rec)
      assert_empty import.issues, "enrolled=#{enrolled.inspect}"
      assert_equal rec, import.record
    end
  end

  test "round-trip preserves tribe display present and absent and multiple affiliations" do
    cases = [
      record(affiliations: [ affiliation(tribe: tribe_coding(display: "Synthetic Tribe One")) ], community: nil),
      record(affiliations: [ affiliation(tribe: tribe_coding(display: nil)) ], community: nil),
      record(affiliations: [], community: nil),
      record(
        affiliations: [
          affiliation(tribe: tribe_coding(code: "SYN-T01"), enrolled: true),
          affiliation(tribe: tribe_coding(code: "SYN-T02", display: nil), enrolled: false)
        ],
        community: community_coding
      )
    ]
    cases.each do |rec|
      import = round_trip(rec)
      assert_empty import.issues
      assert_equal rec, import.record
    end
  end

  test "round-trip keeps unrelated Patient extensions in place" do
    other = { "url" => OTHER_EXTENSION_URL, "valueString" => "unchanged" }
    base = patient_hash("extension" => [ other ])
    rec = record(community: nil)
    patient_out = svc.apply(base, rec)
    assert_equal other, patient_out["extension"].first
    import = svc.from_patient(patient_out)
    assert_equal other, svc.apply(base, import.record)["extension"].first
  end

  # --- reconcile ---

  test "reconcile requires both keyword arguments" do
    rec = record
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "1",
      codes: { "SYN-T01" => :active }
    )
    assert_raises(ArgumentError) { svc.reconcile(rec) }
    assert_raises(ArgumentError) { svc.reconcile(rec, tribe_code_set: tribe_set) }
    assert_raises(ArgumentError) { svc.reconcile(rec, community_code_set: tribe_set) }
    assert svc.reconcile(rec, tribe_code_set: nil, community_code_set: nil)
  end

  test "reconcile rejects non-Record and invalid code set types" do
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "1",
      codes: { "SYN-T01" => :active }
    )
    assert_raises(ArgumentError) { svc.reconcile({ affiliations: [], community: nil }, tribe_code_set: nil, community_code_set: nil) }
    assert_raises(ArgumentError) do
      svc.reconcile(record, tribe_code_set: { "SYN-T01" => :active }, community_code_set: nil)
    end
    assert_raises(ArgumentError) do
      svc.reconcile(record, tribe_code_set: nil, community_code_set: { "SYN-C01" => :active })
    end
    assert svc.reconcile(record, tribe_code_set: tribe_set, community_code_set: nil)
  end

  test "reconcile flags only community unverifiable when tribe active in set and community set nil" do
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "2026-01",
      codes: { "SYN-T01" => :active }
    )
    rec = record(community: community_coding)

    result = svc.reconcile(rec, tribe_code_set: tribe_set, community_code_set: nil)

    refute result.clean?
    assert_equal 1, result.flags.size
    flag = result.flags.sole
    assert_equal :community, flag.field
    assert_equal :unverifiable, flag.status
    assert_nil flag.code_set_version
  end

  test "reconcile leaves record unchanged and flags non-active tribe and community codes" do
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "2026-01",
      codes: { "SYN-T01" => :active, "SYN-T02" => :deprecated }
    )
    community_set = Corvid::TribalAffiliationCodeSet.new(
      system: COMMUNITY_SYSTEM,
      version: "2026-01",
      codes: { "SYN-C01" => :active, "SYN-C99" => :deprecated }
    )
    rec = record(
      affiliations: [
        affiliation(tribe: tribe_coding(code: "SYN-T02"), enrolled: true),
        affiliation(tribe: tribe_coding(code: "SYN-T99"), enrolled: false)
      ],
      community: community_coding(code: "SYN-C99")
    )

    result = svc.reconcile(rec, tribe_code_set: tribe_set, community_code_set: community_set)

    assert_same rec, result.record
    refute result.clean?
    assert_equal 3, result.flags.size

    tribe_flags = result.flags.select { |f| f.field == :tribe }
    assert_equal [ 0, 1 ], tribe_flags.map(&:index)
    assert_equal :deprecated, tribe_flags[0].status
    assert_equal :unknown, tribe_flags[1].status
    assert_equal "2026-01", tribe_flags[0].code_set_version

    community_flag = result.flags.find { |f| f.field == :community }
    assert_nil community_flag.index
    assert_equal :deprecated, community_flag.status
  end

  test "reconcile flags unverifiable when code set is nil but coding is present" do
    rec = record(community: community_coding)
    result = svc.reconcile(rec, tribe_code_set: nil, community_code_set: nil)
    refute result.clean?
    assert_equal 2, result.flags.size
    assert result.flags.all? { |f| f.status == :unverifiable }
    assert result.flags.all? { |f| f.code_set_version.nil? }
  end

  test "reconcile clean when no codings to check or all active" do
    empty = record(affiliations: [], community: nil)
    assert_predicate svc.reconcile(empty, tribe_code_set: nil, community_code_set: nil), :clean?

    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "1",
      codes: { "SYN-T01" => :active }
    )
    community_set = Corvid::TribalAffiliationCodeSet.new(
      system: COMMUNITY_SYSTEM,
      version: "1",
      codes: { "SYN-C01" => :active }
    )
    rec = record
    assert_predicate svc.reconcile(rec, tribe_code_set: tribe_set, community_code_set: community_set), :clean?
  end

  test "reconcile flags wrong_system on tribe coding" do
    tribe_set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "1",
      codes: { "SYN-T01" => :active }
    )
    rec = record(
      affiliations: [
        affiliation(tribe: svc::Coding.new(system: "https://terminology.example.org/CodeSystem/other", code: "SYN-T01"))
      ],
      community: nil
    )
    flag = svc.reconcile(rec, tribe_code_set: tribe_set, community_code_set: nil).flags.sole
    assert_equal :wrong_system, flag.status
  end

  test "Issue retains extension url and raw hash" do
    ext = { "url" => svc::EXTENSION_URL, "extension" => [] }
    import = svc.from_patient(patient_hash("extension" => [ ext ]))
    issue = import.issues.sole
    assert_equal svc::EXTENSION_URL, issue.url
    assert_equal ext, issue.raw
  end

  # --- amendment 3: strict top-level keys, apply refusal, mixed keys, deep-frozen raw ---

  def valid_tribal_sub
    {
      "url" => "tribalAffiliation",
      "valueCodeableConcept" => {
        "coding" => [ { "system" => TRIBE_SYSTEM, "code" => "SYN-T01", "display" => "Synthetic Tribe One" } ]
      }
    }
  end

  def valid_tribal_ext
    { "url" => svc::EXTENSION_URL, "extension" => [ valid_tribal_sub ] }
  end

  def valid_community_ext(code: "SYN-C01")
    {
      "url" => svc::COMMUNITY_EXTENSION_URL,
      "valueCoding" => { "system" => COMMUNITY_SYSTEM, "code" => code, "display" => "Synthetic Community #{code}" }
    }
  end

  # A tribal extension whose CodeableConcept carries text the record cannot hold.
  def text_tribal_ext
    ext = valid_tribal_ext
    ext["extension"].first["valueCodeableConcept"]["text"] = "Synthetic Tribe Two"
    ext
  end

  def assert_whole_extension_unexpected(ext)
    import = svc.from_patient(patient_hash("extension" => [ ext ]))

    assert_empty import.record.affiliations, "nothing may be mapped from an extension with an unexpected key"
    issue = import.issues.sole
    assert_equal :unexpected_sub_extension, issue.kind
    assert_equal svc::EXTENSION_URL, issue.url
    assert_equal ext, issue.raw
  end

  test "from_patient reports unexpected_sub_extension when US Core extension carries an id key" do
    assert_whole_extension_unexpected(valid_tribal_ext.merge("id" => "aff-syn-1"))
  end

  test "from_patient reports unexpected_sub_extension when US Core extension carries modifierExtension" do
    modifier = { "url" => OTHER_EXTENSION_URL, "valueBoolean" => true }
    assert_whole_extension_unexpected(valid_tribal_ext.merge("modifierExtension" => [ modifier ]))
  end

  test "from_patient reports unexpected_sub_extension when US Core extension carries a Symbol key" do
    assert_whole_extension_unexpected(valid_tribal_ext.merge(note: "synthetic note"))
  end

  test "apply raises UnmappedExtensionsError rather than dropping a tribal extension import could not map" do
    patient = patient_hash("extension" => [ text_tribal_ext ])
    before = patient.deep_dup
    import = svc.from_patient(patient)
    assert_empty import.record.affiliations
    assert_equal [ :invalid_tribal_affiliation ], import.issues.map(&:kind)

    error = assert_raises(svc::UnmappedExtensionsError) { svc.apply(patient, import.record) }

    assert_kind_of StandardError, error
    assert_not_kind_of ArgumentError, error
    assert_equal [ :invalid_tribal_affiliation ], error.issues.map(&:kind)
    assert_equal import.issues, error.issues
    refute_includes error.message, "Synthetic Tribe Two"
    refute_includes error.message, "SYN-T01"
    refute_includes error.message, "Synthetic Tribe One"
    assert_equal before, patient, "apply must not mutate its input"
  end

  test "apply raises UnmappedExtensionsError with two duplicate_community issues" do
    patient = patient_hash("extension" => [ valid_community_ext(code: "SYN-C01"), valid_community_ext(code: "SYN-C02") ])
    before = patient.deep_dup

    error = assert_raises(svc::UnmappedExtensionsError) { svc.apply(patient, record(community: community_coding)) }

    assert_not_kind_of ArgumentError, error
    assert_equal %i[duplicate_community duplicate_community], error.issues.map(&:kind)
    refute_includes error.message, "SYN-C01"
    refute_includes error.message, "SYN-C02"
    assert_equal before, patient, "apply must not mutate its input"
  end

  test "apply raises UnmappedExtensionsError when one tribal extension is valid and another is defective" do
    patient = patient_hash("extension" => [ valid_tribal_ext, text_tribal_ext ])
    before = patient.deep_dup
    import = svc.from_patient(patient)
    assert_equal 1, import.record.affiliations.size

    error = assert_raises(svc::UnmappedExtensionsError) { svc.apply(patient, import.record) }

    assert_not_kind_of ArgumentError, error
    assert_equal [ :invalid_tribal_affiliation ], error.issues.map(&:kind)
    assert_equal before, patient, "apply must not mutate its input"
  end

  test "from_patient reports invalid_tribal_affiliation for a tribalAffiliation with mixed String and Symbol keys" do
    sub = valid_tribal_sub.merge(extra: 1)
    ext = { "url" => svc::EXTENSION_URL, "extension" => [ sub ] }

    import = svc.from_patient(patient_hash("extension" => [ ext ]))

    assert_empty import.record.affiliations
    assert_equal [ :invalid_tribal_affiliation ], import.issues.map(&:kind)
  end

  test "from_patient reports invalid_community for a community extension with mixed String and Symbol keys" do
    ext = valid_community_ext.merge(extra: 1)

    import = svc.from_patient(patient_hash("extension" => [ ext ]))

    assert_nil import.record.community
    assert_equal [ :invalid_community ], import.issues.map(&:kind)
  end

  test "from_patient reports unexpected_sub_extension when the extension array holds only nil" do
    ext = { "url" => svc::EXTENSION_URL, "extension" => [ nil ] }

    import = svc.from_patient(patient_hash("extension" => [ ext ]))

    assert_empty import.record.affiliations
    assert_equal [ :unexpected_sub_extension ], import.issues.map(&:kind)
  end

  test "Issue raw is a deeply frozen copy independent of the input" do
    sub = { "url" => "syntheticUnknown", "valueString" => "synthetic" }
    ext = { "url" => svc::EXTENSION_URL, "extension" => [ sub ] }
    expected = ext.deep_dup

    issue = svc.from_patient(patient_hash("extension" => [ ext ])).issues.sole

    assert_predicate issue.raw, :frozen?
    assert_predicate issue.raw["extension"], :frozen?
    assert_predicate issue.raw["extension"].first, :frozen?

    sub["valueString"] = "changed"
    ext["extension"] << { "url" => "isEnrolled", "valueBoolean" => true }
    ext["id"] = "aff-syn-9"
    assert_equal expected, issue.raw
  end
end
