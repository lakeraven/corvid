# frozen_string_literal: true

require "test_helper"
require_relative "../../support/decision_clock_test_helpers"
require_relative "../../support/case_referral_builders"

class Corvid::DecisionClockTest < ActiveSupport::TestCase
  include DecisionClockTestHelpers
  include CaseReferralBuilders

  TENANT = "tnt_dec_clock"
  FACILITY = "fac_dec_clock"
  OTHER_TENANT = "tnt_dec_clock_other"
  PATIENT = "pt_dec_clock"

  RECEIVED_DAY = Date.new(2001, 4, 6)
  OVERDUE_CHECK_DAY = Date.new(2001, 4, 21) # D+15

  teardown do
    Corvid.reset_configuration!
    Corvid::TenantContext.reset!
  end

  test "omitting tenant raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::DecisionClock.new(tenant: nil) }
  end

  test "undecided referral on D+15 is decision overdue by 1 day with 14-day limit" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_overdue")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    clock = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY)
    result = clock.check(referral, on: OVERDUE_CHECK_DAY)
    assert_equal :decision_overdue, result.status
    assert_equal "decision overdue", result.label
    assert_equal 15, result.elapsed_days
    assert_equal 14, result.decision_time_days
    assert_equal 1, result.overdue_by_days
    assert result.overdue?
    refute result.on_time?
    refute result.late?
  end

  test "denied on D+20 is decided late with elapsed 20 days" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_late")
      travel_to(denver_local_time(2001, 4, 6, 9, 0, 0)) { referral.submit! }
      travel_to(denver_local_time(2001, 4, 26, 15, 0, 0)) do
        referral.begin_eligibility_review!
        referral.mark_denied!
      end
    end
    clock = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY)
    result = clock.check(referral, on: Date.new(2001, 4, 26))
    assert_equal :decided_late, result.status
    assert_equal "decided late", result.label
    assert_equal 20, result.elapsed_days
    assert result.late?
    refute result.on_time?
    refute result.overdue?
    assert_nil result.overdue_by_days
  end

  test "missing decision time configuration returns decision_time_not_configured not on time" do
    configure_decision_clock_tenant_only!(tenant: TENANT, zones: { FACILITY => "America/Denver" })
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_no_cfg")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    clock = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY)
    result = clock.check(referral, on: Date.new(2001, 4, 10))
    assert_equal :decision_time_not_configured, result.status
    assert_equal "decision time not configured", result.label
    assert_equal 4, result.elapsed_days
    refute result.on_time?
    refute result.late?
    refute result.overdue?
  end

  test "referral without submitted_at is clock not started" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_legacy")
      referral.update_columns(status: "submitted", submitted_at: nil)
      referral.reload
    end
    clock = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY)
    result = clock.check(referral, on: OVERDUE_CHECK_DAY)
    assert_equal :clock_not_started, result.status
    assert_equal "clock not started", result.label
    assert_nil result.elapsed_days
    refute result.overdue?
  end

  test "cancelled referral reports cancelled" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_cancel")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) do
        referral.submit!
        referral.cancel!
      end
    end
    result = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: OVERDUE_CHECK_DAY)
    assert_equal :cancelled, result.status
    assert_nil result.elapsed_days
  end

  test "nil facility zone uses nil key in facility_time_zones map" do
    configure_decision_clock_tenant_only!(tenant: TENANT, decision_days: 14, zones: { nil => "America/Denver" })
    referral = nil
    with_tenant(TENANT) do
      kase = create_case_row(patient_identifier: PATIENT, facility_identifier: nil)
      referral = create_prc_referral_row(
        kase: kase, referral_identifier: "rf_dc_nil_fac", facility_identifier: nil
      )
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    result = Corvid::DecisionClock.new(tenant: TENANT).check(referral, on: Date.new(2001, 4, 8))
    assert_equal :pending, result.status
  end

  test "facility without configured time zone reports facility_time_zone_not_configured" do
    configure_decision_clock_tenant_only!(tenant: TENANT, zones: {})
    Corvid.configuration.decision_time_days = { TENANT => { "prc" => 14 } }
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_no_tz")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    result = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: RECEIVED_DAY)
    assert_equal :facility_time_zone_not_configured, result.status
    assert_nil result.elapsed_days
  end

  test "denied with decided_at before submitted_at is decision_time_not_recorded" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_bad_dec_ts")
      submitted_at = denver_local_time(2001, 4, 10, 10, 0, 0)
      decided_at = denver_local_time(2001, 4, 8, 10, 0, 0)
      referral.update_columns(status: "denied", submitted_at: submitted_at, decided_at: decided_at)
      referral.reload
    end
    result = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: Date.new(2001, 4, 20))
    assert_equal :decision_time_not_recorded, result.status
    assert_nil result.elapsed_days
    refute result.on_time?
  end

  test "check on rejects DateTime Time and String calendar days" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_arg_on")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    clock = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY)
    INVALID_CALENDAR_DAY_ARGUMENTS.each do |bad|
      assert_raises(ArgumentError) { clock.check(referral, on: bad) }
    end
    assert_kind_of Corvid::DecisionClock::Result, clock.check(referral, on: Date.new(2001, 4, 10))
    assert_kind_of Corvid::DecisionClock::Result, clock.check(referral, on: nil)
  end

  test "decided terminal status without decided_at is decision_time_not_recorded" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_no_dec_ts")
      referral.update_columns(status: "denied", submitted_at: Time.utc(2001, 4, 6, 16, 0, 0), decided_at: nil)
      referral.reload
    end
    result = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: Date.new(2001, 4, 20))
    assert_equal :decision_time_not_recorded, result.status
    assert_nil result.elapsed_days
  end

  test "decision on a later local day than on is treated as not yet made" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_future_dec")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
      travel_to(denver_local_time(2001, 4, 20, 10, 0, 0)) do
        referral.begin_eligibility_review!
        referral.mark_denied!
      end
    end
    result = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: Date.new(2001, 4, 15))
    assert_equal :pending, result.status
    assert_equal 9, result.elapsed_days
    refute result.overdue?
  end

  test "submission on a later local day than on is clock_not_started" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_future_sub")
      travel_to(denver_local_time(2001, 4, 10, 10, 0, 0)) { referral.submit! }
    end
    result = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: Date.new(2001, 4, 8))
    assert_equal :clock_not_started, result.status
  end

  test "elapsed days use facility local calendar not UTC day boundary" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_tz_edge")
      # 2001-03-05 05:30 UTC is still 2001-03-04 evening in Denver (MST)
      travel_to(Time.utc(2001, 3, 5, 5, 30, 0)) { referral.submit! }
    end
    result = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: Date.new(2001, 3, 4))
    assert_equal :pending, result.status
    assert_equal 0, result.elapsed_days
    result_utc_day = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: Date.new(2001, 3, 5))
    assert_equal 1, result_utc_day.elapsed_days
  end

  test "check does not mutate the referral" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_readonly")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
    end
    snapshot = referral.attributes.slice("status", "submitted_at", "decided_at", "updated_at")
    Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: OVERDUE_CHECK_DAY)
    assert_equal snapshot, referral.reload.attributes.slice("status", "submitted_at", "decided_at", "updated_at")
  end

  test "cross-tenant referral raises CrossTenantAccessError" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    other_referral = nil
    with_tenant(OTHER_TENANT) do
      other_referral = build_submitted_referral!(
        referral_identifier: "rf_dc_xtenant", tenant_identifier: OTHER_TENANT
      )
    end
    clock = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY)
    assert_raises(Corvid::CrossTenantAccessError) { clock.check(other_referral) }
  end

  test "facility-scoped service rejects another facility's referral" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_fac_mismatch", facility_identifier: "fac_other")
    end
    clock = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY)
    assert_raises(Corvid::CrossTenantAccessError) { clock.check(referral) }
  end

  test "14-day limit boundary for undecided pending and decided on time versus late" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    undecided = on_time = late = nil
    with_tenant(TENANT) do
      undecided = build_submitted_referral!(referral_identifier: "rf_dc_bd_und")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { undecided.submit! }

      on_time = build_submitted_referral!(referral_identifier: "rf_dc_bd_on")
      travel_to(denver_local_time(2001, 4, 6, 9, 0, 0)) { on_time.submit! }
      travel_to(denver_local_time(2001, 4, 20, 11, 0, 0)) do
        on_time.begin_eligibility_review!
        on_time.mark_denied!
      end

      late = build_submitted_referral!(referral_identifier: "rf_dc_bd_late")
      travel_to(denver_local_time(2001, 4, 6, 8, 0, 0)) { late.submit! }
      travel_to(denver_local_time(2001, 4, 21, 11, 0, 0)) do
        late.begin_eligibility_review!
        late.mark_denied!
      end
    end
    clock = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY)
    day_14 = Date.new(2001, 4, 20)
    day_15 = Date.new(2001, 4, 21)

    undecided_result = clock.check(undecided, on: day_14)
    assert_equal :pending, undecided_result.status
    assert_equal 14, undecided_result.elapsed_days
    refute undecided_result.overdue?

    on_time_result = clock.check(on_time, on: day_14)
    assert_equal :decided_on_time, on_time_result.status
    assert_equal 14, on_time_result.elapsed_days
    assert on_time_result.on_time?

    late_result = clock.check(late, on: day_15)
    assert_equal :decided_late, late_result.status
    assert_equal 15, late_result.elapsed_days
    assert late_result.late?
  end

  test "on_time? is true only for decided_on_time" do
    configure_decision_clock!(tenant: TENANT, facility: FACILITY)
    referral = nil
    with_tenant(TENANT) do
      referral = build_submitted_referral!(referral_identifier: "rf_dc_ontime")
      travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) { referral.submit! }
      travel_to(denver_local_time(2001, 4, 15, 10, 0, 0)) do
        referral.begin_eligibility_review!
        referral.mark_denied!
      end
    end
    result = Corvid::DecisionClock.new(tenant: TENANT, facility: FACILITY).check(referral, on: Date.new(2001, 4, 15))
    assert_equal :decided_on_time, result.status
    assert result.on_time?
    refute result.late?
    refute result.overdue?
  end

  private

  def build_submitted_referral!(referral_identifier:, facility_identifier: FACILITY, tenant_identifier: TENANT)
    kase = create_case_row(patient_identifier: PATIENT, facility_identifier: facility_identifier)
    create_prc_referral_row(
      kase: kase,
      referral_identifier: referral_identifier,
      facility_identifier: facility_identifier,
      tenant_identifier: tenant_identifier
    )
  end
end
