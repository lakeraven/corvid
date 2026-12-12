# frozen_string_literal: true

require "test_helper"
require "pp"

# corvid#420: worklist of exempt members the state nonetheless flagged for work
# reporting or renewal; a missing record reads unknown, never not_exempt.
class Corvid::ExemptionAtRiskWorklistTest < ActiveSupport::TestCase
  TENANT = "tnt_420"
  OTHER_TENANT = "tnt_420_other"
  FAC_A = "fac_420_a"
  FAC_B = "fac_420_b"
  STAFF = "staff_420_1"
  EARLY_ON = Date.new(2026, 6, 1)
  LATE_ON = Date.new(2026, 6, 15)
  T0 = Time.utc(2026, 5, 1, 12, 0, 0)

  def exemption(person, status:, recorded_at: T0, evidence: "evtok_420_wl")
    Corvid::MedicaidExemptionRecord.create!(
      person_identifier: person,
      status: status,
      basis: "state_medicaid_record",
      evidence_token: evidence,
      recorded_by_identifier: STAFF,
      recorded_at: recorded_at,
      facility_identifier: FAC_A
    )
  end

  def flag(person, flag_type:, flagged_on:, facility: FAC_A, cleared_at: nil)
    Corvid::MedicaidStateFlag.create!(
      person_identifier: person,
      flag_type: flag_type,
      flagged_on: flagged_on,
      source_token: "srctok_420_#{person}_#{flag_type}",
      recorded_by_identifier: STAFF,
      facility_identifier: facility,
      cleared_at: cleared_at
    )
  end

  def entry_for(entries, person)
    entries.find { |e| e.person_identifier == person }
  end

  test "entries raises without tenant context" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ExemptionAtRiskWorklist.entries
    end
  end

  test "includes exempt member with an open state flag" do
    with_tenant(TENANT) do
      person = "per_420_included"
      row = exemption(person, status: "exempt")
      flag(person, flag_type: "work_reporting", flagged_on: EARLY_ON)

      entries = Corvid::ExemptionAtRiskWorklist.entries
      assert_equal 1, entries.size
      entry = entries.first
      assert_equal person, entry.person_identifier
      assert_equal %w[work_reporting], entry.flag_types
      assert_equal EARLY_ON, entry.earliest_flagged_on
      assert_equal row.id, entry.exemption_record.id
    end
  end

  test "entry inspect filters person_identifier" do
    with_tenant(TENANT) do
      person = "per_420_inspect"
      exemption(person, status: "exempt", evidence: "evtok_420_wl_inspect")
      flag(person, flag_type: "work_reporting", flagged_on: EARLY_ON)

      entry = Corvid::ExemptionAtRiskWorklist.entries.first
      inspected = entry.inspect
      refute_includes inspected, person
      assert_includes inspected, "[FILTERED]"
      assert_equal person, entry.person_identifier
    end
  end

  test "excludes unknown not_exempt cleared-only and flag-free exempt members" do
    with_tenant(TENANT) do
      flag("per_420_unknown_only", flag_type: "work_reporting", flagged_on: EARLY_ON)

      exemption("per_420_not_exempt", status: "not_exempt")
      flag("per_420_not_exempt", flag_type: "six_month_renewal", flagged_on: EARLY_ON)

      exemption("per_420_cleared", status: "exempt")
      flag("per_420_cleared", flag_type: "work_reporting", flagged_on: EARLY_ON,
           cleared_at: Time.utc(2026, 6, 2, 12, 0, 0))

      exemption("per_420_no_flag", status: "exempt")

      exemption("per_420_superseded", status: "exempt", recorded_at: T0)
      exemption("per_420_superseded", status: "not_exempt", recorded_at: T0 + 1.day, evidence: "evtok_420_sup")
      flag("per_420_superseded", flag_type: "work_reporting", flagged_on: EARLY_ON)

      assert_empty Corvid::ExemptionAtRiskWorklist.entries
    end
  end

  test "excludes member whose current exemption status is unknown" do
    with_tenant(TENANT) do
      person = "per_420_unknown_status"
      exemption(person, status: "unknown", evidence: "evtok_420_wl_unknown")
      flag(person, flag_type: "work_reporting", flagged_on: EARLY_ON)

      assert_nil entry_for(Corvid::ExemptionAtRiskWorklist.entries, person)
    end
  end

  test "includes member when later exempt row supersedes earlier not_exempt" do
    with_tenant(TENANT) do
      person = "per_420_flipped"
      exemption(person, status: "not_exempt", recorded_at: T0, evidence: "evtok_420_flip_1")
      row = exemption(person, status: "exempt", recorded_at: T0 + 1.day, evidence: "evtok_420_flip_2")
      flag(person, flag_type: "six_month_renewal", flagged_on: LATE_ON)

      entry = entry_for(Corvid::ExemptionAtRiskWorklist.entries, person)
      assert entry
      assert_equal row.id, entry.exemption_record.id
    end
  end

  test "orders by earliest_flagged_on then person_identifier and aggregates flag types" do
    with_tenant(TENANT) do
      exemption("per_420_b", status: "exempt")
      flag("per_420_b", flag_type: "six_month_renewal", flagged_on: LATE_ON)
      flag("per_420_b", flag_type: "work_reporting", flagged_on: LATE_ON + 1)

      exemption("per_420_a", status: "exempt")
      flag("per_420_a", flag_type: "work_reporting", flagged_on: EARLY_ON)

      ids = Corvid::ExemptionAtRiskWorklist.entries.map(&:person_identifier)
      assert_equal %w[per_420_a per_420_b], ids
      assert_equal %w[six_month_renewal work_reporting], entry_for(Corvid::ExemptionAtRiskWorklist.entries, "per_420_b").flag_types
    end
  end

  test "does not combine another tenant's exempt record with this tenant's flag" do
    with_tenant(OTHER_TENANT) do
      exemption("per_420_cross", status: "exempt")
    end
    with_tenant(TENANT) do
      flag("per_420_cross", flag_type: "work_reporting", flagged_on: EARLY_ON)
      assert_empty Corvid::ExemptionAtRiskWorklist.entries
    end
  end

  test "facility_identifier limits which open flags are considered" do
    with_tenant(TENANT) do
      person = "per_420_fac"
      exemption(person, status: "exempt")
      flag(person, flag_type: "work_reporting", flagged_on: EARLY_ON, facility: FAC_A)
      flag(person, flag_type: "six_month_renewal", flagged_on: LATE_ON, facility: FAC_B)

      all_entries = Corvid::ExemptionAtRiskWorklist.entries
      assert_equal 1, all_entries.size
      assert_equal %w[six_month_renewal work_reporting], all_entries.first.flag_types

      fac_a_only = Corvid::ExemptionAtRiskWorklist.entries(facility_identifier: FAC_A)
      assert_equal 1, fac_a_only.size
      assert_equal %w[work_reporting], fac_a_only.first.flag_types
      assert_equal EARLY_ON, fac_a_only.first.earliest_flagged_on

      assert_empty Corvid::ExemptionAtRiskWorklist.entries(facility_identifier: "fac_420_missing")
    end
  end

  test "lists exempt member once when flag person_identifier differs only by padding" do
    with_tenant(TENANT) do
      person = "per_420_ws"
      exemption(person, status: "exempt", evidence: "evtok_420_ws")
      Corvid::MedicaidStateFlag.create!(
        person_identifier: " #{person} ",
        flag_type: "work_reporting",
        flagged_on: EARLY_ON,
        source_token: "srctok_420_ws_pad",
        recorded_by_identifier: STAFF,
        facility_identifier: FAC_A
      )

      entries = Corvid::ExemptionAtRiskWorklist.entries
      assert_equal 1, entries.size
      assert_equal person, entries.first.person_identifier
    end
  end

  test "entry pretty_print omits person_identifier and shows FILTERED" do
    with_tenant(TENANT) do
      person = "per_420_pp"
      exemption(person, status: "exempt", evidence: "evtok_420_pp")
      flag(person, flag_type: "work_reporting", flagged_on: EARLY_ON)

      entry = Corvid::ExemptionAtRiskWorklist.entries.first
      buf = +""
      PP.pp(entry, buf)
      refute_includes buf, person
      assert_includes buf, "[FILTERED]"
    end
  end
end
