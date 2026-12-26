# frozen_string_literal: true

require "test_helper"
require_relative "../../support/decision_clock_test_helpers"
require_relative "../../support/case_referral_builders"

class Corvid::DecisionTimeReportTest < ActiveSupport::TestCase
  include DecisionClockTestHelpers
  include CaseReferralBuilders

  TENANT = "tnt_dec_rpt"
  TENANT_B = "tnt_dec_rpt_b"
  FACILITY = "fac_dec_rpt"
  FACILITY_B = "fac_dec_rpt_b"
  PATIENT = "pt_dec_rpt"

  teardown do
    Corvid.reset_configuration!
    Corvid::TenantContext.reset!
  end

  test "by_fiscal_year includes counts for every reportable status with zeros" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    with_tenant(TENANT) do
      referral = build_referral!("rf_fy_counts")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).by_fiscal_year(2001)
    assert_equal 2001, report[:fiscal_year]
    DECISION_CLOCK_STATUSES_IN_COUNTS.each do |status|
      assert report[:counts].key?(status), "expected count key #{status}"
      assert_kind_of Integer, report[:counts][status]
    end
    refute report[:counts].key?(:clock_not_started)
    refute report[:counts].key?(:facility_time_zone_not_configured)
  end

  test "by_fiscal_year membership uses submitted_at local date in facility zone" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    in_fy = nil
    out_fy = nil
    with_tenant(TENANT) do
      in_fy = build_referral!("rf_fy_in")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { in_fy.submit! }
      out_fy = build_referral!("rf_fy_out")
      travel_to(denver_local_time(2000, 9, 30, 23, 0, 0)) { out_fy.submit! }
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).by_fiscal_year(2001, on: Date.new(2001, 5, 1))
    identifiers = report[:entries].map { |e| e[:referral_identifier] }
    assert_includes identifiers, in_fy.referral_identifier
    refute_includes identifiers, out_fy.referral_identifier
  end

  test "late denial appears as decided_late in fiscal year report" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_referral!("rf_fy_late")
      travel_to(denver_local_time(2001, 4, 6, 9, 0, 0)) { referral.submit! }
      travel_to(denver_local_time(2001, 4, 26, 15, 0, 0)) do
        referral.begin_eligibility_review!
        referral.mark_denied!
      end
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).by_fiscal_year(2001, on: Date.new(2001, 4, 26))
    entry = report[:entries].find { |e| e[:referral_identifier] == referral.referral_identifier }
    refute_nil entry
    assert_equal :decided_late, entry[:status]
    assert_equal 20, entry[:elapsed_days]
    assert_operator report[:counts][:decided_late], :>=, 1
  end

  test "clock_not_started counter counts in-scope referrals without submitted_at excluding draft and cancelled" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    with_tenant(TENANT) do
      legacy = build_referral!("rf_fy_legacy")
      legacy.update_columns(status: "submitted", submitted_at: nil)
      draft = build_referral!("rf_fy_draft")
      cancelled = build_referral!("rf_fy_cx")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) do
        cancelled.submit!
        cancelled.cancel!
      end
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).by_fiscal_year(2001)
    assert_equal 1, report[:clock_not_started]
  end

  test "time_zone_unknown lists submitted referrals whose facility has no zone" do
    configure_decision_clock_tenant_only!(tenant: TENANT, zones: { FACILITY => "America/Denver" })
    Corvid.configuration.decision_time_days = { TENANT => { "prc" => 14 } }
    unknown = nil
    with_tenant(TENANT) do
      unknown = build_referral!("rf_fy_tz_unk", facility_identifier: "fac_no_zone_cfg")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { unknown.submit! }
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT).by_fiscal_year(2001)
    assert_includes report[:time_zone_unknown], unknown.referral_identifier
    refute report[:entries].any? { |e| e[:referral_identifier] == unknown.referral_identifier }
  end

  test "overdue daily report lists overdue undecided referrals with overdue_by_days" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_referral!("rf_daily_od")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).overdue(on: Date.new(2001, 4, 21))
    row = report[:overdue].find { |e| e[:referral_identifier] == referral.referral_identifier }
    refute_nil row
    assert_equal 15, row[:elapsed_days]
    assert_equal 1, row[:overdue_by_days]
  end

  test "overdue undetermined includes clock not started and missing zone excluding draft and cancelled" do
    legacy = no_zone = draft = cancelled = nil
    with_tenant(TENANT) do
      legacy = build_referral!("rf_daily_legacy")
      legacy.update_columns(status: "submitted", submitted_at: nil)

      no_zone = build_referral!("rf_daily_no_tz", facility_identifier: "fac_daily_no_zone")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { no_zone.submit! }

      draft = build_referral!("rf_daily_draft")
      cancelled = build_referral!("rf_daily_cx")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) do
        cancelled.submit!
        cancelled.cancel!
      end
    end
    configure_decision_clock_tenant_only!(tenant: TENANT, zones: { FACILITY => "America/Denver" })
    Corvid.configuration.decision_time_days = { TENANT => { "prc" => 14 } }

    report = Corvid::DecisionTimeReport.new(tenant: TENANT).overdue(on: Date.new(2001, 4, 21))
    assert_empty report[:overdue]

    legacy_row = report[:undetermined].find { |e| e[:referral_identifier] == legacy.referral_identifier }
    refute_nil legacy_row
    assert_equal :clock_not_started, legacy_row[:status]

    no_zone_row = report[:undetermined].find { |e| e[:referral_identifier] == no_zone.referral_identifier }
    refute_nil no_zone_row
    assert_equal :facility_time_zone_not_configured, no_zone_row[:status]

    undet_ids = report[:undetermined].map { |e| e[:referral_identifier] }
    refute_includes undet_ids, draft.referral_identifier
    refute_includes undet_ids, cancelled.referral_identifier
    excluded = [ draft.referral_identifier, cancelled.referral_identifier ]
    refute report[:overdue].any? { |e| excluded.include?(e[:referral_identifier]) }
  end

  test "overdue undetermined lists decided referral missing decided_at as decision_time_not_recorded" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_referral!("rf_daily_no_dec_ts")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
      referral.update_columns(status: "denied", decided_at: nil)
      referral.reload
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).overdue(on: Date.new(2001, 4, 21))
    row = report[:undetermined].find { |e| e[:referral_identifier] == referral.referral_identifier }
    refute_nil row
    assert_equal :decision_time_not_recorded, row[:status]
    refute report[:overdue].any? { |e| e[:referral_identifier] == referral.referral_identifier }
  end

  test "overdue undetermined lists decided referral without facility zone when decided_at is set" do
    configure_decision_clock_tenant_only!(tenant: TENANT, zones: { FACILITY => "America/Denver" })
    Corvid.configuration.decision_time_days = { TENANT => { "prc" => 14 } }
    referral = nil
    with_tenant(TENANT) do
      referral = build_referral!("rf_daily_dec_no_tz", facility_identifier: "fac_daily_dec_no_zone")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
      travel_to(denver_local_time(2001, 4, 20, 10, 0, 0)) do
        referral.begin_eligibility_review!
        referral.mark_denied!
      end
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT).overdue(on: Date.new(2001, 4, 21))
    row = report[:undetermined].find { |e| e[:referral_identifier] == referral.referral_identifier }
    refute_nil row
    assert_equal :facility_time_zone_not_configured, row[:status]
    refute report[:overdue].any? { |e| e[:referral_identifier] == referral.referral_identifier }
  end

  test "overdue with on nil omits undetermined decision time and zone gaps" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    missing_decided_at = no_zone = nil
    with_tenant(TENANT) do
      missing_decided_at = build_referral!("rf_daily_nil_on_dec")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { missing_decided_at.submit! }
      missing_decided_at.update_columns(status: "denied", decided_at: nil)

      no_zone = build_referral!("rf_daily_nil_on_tz", facility_identifier: "fac_nil_on_zone")
      travel_to(denver_local_time(2001, 4, 6, 11, 0, 0)) { no_zone.submit! }
      travel_to(denver_local_time(2001, 4, 20, 11, 0, 0)) do
        no_zone.begin_eligibility_review!
        no_zone.mark_denied!
      end
    end
    configure_decision_clock_tenant_only!(tenant: TENANT, zones: { FACILITY => "America/Denver" })
    Corvid.configuration.decision_time_days = { TENANT => { "prc" => 14 } }

    report = Corvid::DecisionTimeReport.new(tenant: TENANT).overdue(on: nil)
    ids = (report[:overdue] + report[:undetermined]).map { |e| e[:referral_identifier] }
    refute_includes ids, missing_decided_at.referral_identifier
    refute_includes ids, no_zone.referral_identifier
  end

  test "overdue on and by_fiscal_year on reject DateTime Time and String" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY)
    INVALID_CALENDAR_DAY_ARGUMENTS.each do |bad|
      assert_raises(ArgumentError) { report.overdue(on: bad) }
      assert_raises(ArgumentError) { report.by_fiscal_year(2001, on: bad) }
    end
    assert_kind_of Hash, report.overdue(on: Date.new(2001, 4, 21))
    assert_kind_of Hash, report.overdue(on: nil)
    assert_kind_of Hash, report.by_fiscal_year(2001, on: nil)
  end

  test "by_fiscal_year rejects nil and string fiscal years even with no referrals" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY)
    assert_raises(ArgumentError) { report.by_fiscal_year(nil) }
    assert_raises(ArgumentError) { report.by_fiscal_year("2001") }
  end

  test "overdue undetermined includes unconfigured decision time for undecided referrals" do
    configure_decision_clock_tenant_only!(tenant: TENANT, zones: { FACILITY => "America/Denver" })
    referral = nil
    with_tenant(TENANT) do
      referral = build_referral!("rf_daily_undet")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).overdue(on: Date.new(2001, 4, 21))
    assert_empty report[:overdue]
    undet = report[:undetermined].find { |e| e[:referral_identifier] == referral.referral_identifier }
    refute_nil undet
    assert_equal :decision_time_not_configured, undet[:status]
  end

  test "overdue report never lists decided referrals" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_referral!("rf_daily_decided")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
      travel_to(denver_local_time(2001, 4, 26, 10, 0, 0)) do
        referral.begin_eligibility_review!
        referral.mark_denied!
      end
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).overdue(on: Date.new(2001, 4, 26))
    refute report[:overdue].any? { |e| e[:referral_identifier] == referral.referral_identifier }
    refute report[:undetermined].any? { |e| e[:referral_identifier] == referral.referral_identifier }
  end

  test "report entries expose only referral_identifier status and elapsed_days" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    with_tenant(TENANT) do
      referral = build_referral!("rf_fy_shape")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).by_fiscal_year(2001)
    report[:entries].each do |entry|
      assert_equal %i[referral_identifier status elapsed_days].sort, entry.keys.sort
      refute entry[:referral_identifier].to_s.empty?
    end
  end

  test "facility scope excludes other facilities" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY,
      extra_zones: { FACILITY_B => "America/Denver" })
    a = b = nil
    with_tenant(TENANT) do
      a = build_referral!("rf_fac_a", facility_identifier: FACILITY)
      b = build_referral!("rf_fac_b", facility_identifier: FACILITY_B)
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) do
        a.submit!
        b.submit!
      end
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).by_fiscal_year(2001)
    ids = report[:entries].map { |e| e[:referral_identifier] }
    assert_includes ids, a.referral_identifier
    refute_includes ids, b.referral_identifier
  end

  test "cancelled referral submitted after report on date is clock_not_started and omitted from fy cancelled count" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    on_date = Date.new(2001, 11, 1)
    with_tenant(TENANT) do
      referral = build_referral!("rf_fy_cx_after_on")
      travel_to(denver_local_time(2001, 11, 10, 18, 0, 0)) { referral.submit! }
      travel_to(denver_local_time(2001, 11, 12, 18, 0, 0)) { referral.cancel! }
    end
    result = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral.reload, on: on_date)
    assert_equal :clock_not_started, result.status
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).by_fiscal_year(2002, on: on_date)
    assert_equal 0, report[:counts][:cancelled]
    refute report[:entries].any? { |e| e[:referral_identifier] == referral.referral_identifier }
  end

  test "overdue on date before submission omits referral from overdue and undetermined" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_referral!("rf_daily_pre_sub")
      travel_to(denver_local_time(2001, 4, 10, 10, 0, 0)) { referral.submit! }
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).overdue(on: Date.new(2001, 4, 8))
    combined = (report[:overdue] + report[:undetermined]).map { |e| e[:referral_identifier] }
    refute_includes combined, referral.referral_identifier
  end

  test "tenant scope excludes other tenants" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    Corvid.configuration.decision_time_days = {
      TENANT => { "prc" => 14 },
      TENANT_B => { "prc" => 14 }
    }
    Corvid.configuration.facility_time_zones = {
      TENANT => { FACILITY => "America/Denver" },
      TENANT_B => { FACILITY => "America/Denver" }
    }
    local = foreign = nil
    with_tenant(TENANT) do
      local = build_referral!("rf_tenant_local")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { local.submit! }
    end
    with_tenant(TENANT_B) do
      foreign = build_referral!("rf_tenant_foreign", tenant_identifier: TENANT_B)
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { foreign.submit! }
    end
    report = Corvid::DecisionTimeReport.new(tenant: TENANT, facility: FACILITY).by_fiscal_year(2001)
    ids = report[:entries].map { |e| e[:referral_identifier] }
    assert_includes ids, local.referral_identifier
    refute_includes ids, foreign.referral_identifier
  end

  private

  def build_referral!(referral_identifier, facility_identifier: FACILITY, tenant_identifier: TENANT)
    kase = create_case_row(patient_identifier: PATIENT, facility_identifier: facility_identifier)
    create_prc_referral_row(
      kase: kase,
      referral_identifier: referral_identifier,
      facility_identifier: facility_identifier,
      tenant_identifier: tenant_identifier
    )
  end
end
