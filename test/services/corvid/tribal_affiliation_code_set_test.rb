# frozen_string_literal: true

require "test_helper"

class Corvid::TribalAffiliationCodeSetTest < ActiveSupport::TestCase
  TRIBE_SYSTEM = "https://terminology.example.org/CodeSystem/synthetic-tribe"

  test "new requires non-blank system version and codes hash" do
    assert_raises(ArgumentError) do
      Corvid::TribalAffiliationCodeSet.new(system: "", version: "1", codes: {})
    end
    assert_raises(ArgumentError) do
      Corvid::TribalAffiliationCodeSet.new(system: TRIBE_SYSTEM, version: "", codes: {})
    end
    assert_raises(ArgumentError) do
      Corvid::TribalAffiliationCodeSet.new(system: TRIBE_SYSTEM, version: "1", codes: "not-a-hash")
    end
  end

  test "new rejects code entries whose status is not active or deprecated" do
    assert_raises(ArgumentError) do
      Corvid::TribalAffiliationCodeSet.new(
        system: TRIBE_SYSTEM,
        version: "2026-01",
        codes: { "SYN-T01" => :active, "SYN-T02" => :retired }
      )
    end
  end

  test "status returns active deprecated unknown and wrong_system with exact string match" do
    set = Corvid::TribalAffiliationCodeSet.new(
      system: TRIBE_SYSTEM,
      version: "2026-01",
      codes: {
        "SYN-T01" => :active,
        "SYN-T02" => :deprecated
      }
    )

    active_coding = Corvid::UsCoreTribalAffiliation::Coding.new(
      system: TRIBE_SYSTEM,
      code: "SYN-T01",
      display: "Synthetic Tribe One"
    )
    deprecated_coding = Corvid::UsCoreTribalAffiliation::Coding.new(
      system: TRIBE_SYSTEM,
      code: "SYN-T02"
    )
    unknown_coding = Corvid::UsCoreTribalAffiliation::Coding.new(
      system: TRIBE_SYSTEM,
      code: "SYN-T99"
    )
    wrong_system_coding = Corvid::UsCoreTribalAffiliation::Coding.new(
      system: "https://terminology.example.org/CodeSystem/other",
      code: "SYN-T01"
    )

    assert_equal :active, set.status(active_coding)
    assert_equal :deprecated, set.status(deprecated_coding)
    assert_equal :unknown, set.status(unknown_coding)
    assert_equal :wrong_system, set.status(wrong_system_coding)

    case_folded = Corvid::UsCoreTribalAffiliation::Coding.new(
      system: TRIBE_SYSTEM.upcase,
      code: "syn-t01"
    )
    assert_equal :wrong_system, set.status(case_folded)
  end
end
