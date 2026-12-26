# frozen_string_literal: true

require_relative "../../test/support/decision_clock_test_helpers"

World(DecisionClockTestHelpers)

Given("decision time for PRC is {int} days in time zone {string}") do |days, zone|
  configure_decision_clock!(tenant: @tenant, facility: @facility, decision_days: days, zone: zone)
end

Given("decision time is not configured for PRC") do
  configure_decision_clock_tenant_only!(tenant: @tenant, zones: { @facility => "America/Denver" })
end

Given("a PRC referral {string} submitted on {int}-{int}-{int}") do |referral_id, year, month, day|
  @case ||= Corvid::Case.create!(
    patient_identifier: "pt_dc_feat_#{referral_id}",
    facility_identifier: @facility
  )
  @referral = Corvid::PrcReferral.create!(
    case: @case,
    referral_identifier: referral_id,
    facility_identifier: @facility
  )
  travel_to(denver_local_time(year, month, day, 10, 0, 0)) { @referral.submit! }
  @referral.reload
end

Given("the referral is denied on {int}-{int}-{int}") do |_year, _month, _day|
  year = _year
  month = _month
  day = _day
  travel_to(denver_local_time(year, month, day, 11, 0, 0)) do
    @referral.begin_eligibility_review! if @referral.may_begin_eligibility_review?
    @referral.mark_denied!
  end
  @referral.reload
end

When("the decision clock is evaluated on {int}-{int}-{int}") do |year, month, day|
  clock = Corvid::DecisionClock.new(tenant: @tenant, facility: @facility)
  @decision_clock_result = clock.check(@referral, on: Date.new(year, month, day))
end

When("the fiscal year {int} decision-time report is run on {int}-{int}-{int}") do |fiscal_year, year, month, day|
  report = Corvid::DecisionTimeReport.new(tenant: @tenant, facility: @facility)
  @decision_time_report = report.by_fiscal_year(fiscal_year, on: Date.new(year, month, day))
end

Then("the decision clock status should be {string}") do |label|
  assert_equal label, @decision_clock_result.label
end

Then("the decision clock should show overdue by {int} day") do |days|
  assert_equal days, @decision_clock_result.overdue_by_days
end

Then("the decision clock should not be on time") do
  refute @decision_clock_result.on_time?
end

Then("the report should count the referral as decided late with {int} elapsed days") do |elapsed|
  entry = @decision_time_report[:entries].find { |e| e[:referral_identifier] == @referral.referral_identifier }
  refute_nil entry, "expected referral in report entries"
  assert_equal :decided_late, entry[:status]
  assert_equal elapsed, entry[:elapsed_days]
end

After("@decision_clock") do
  Corvid.reset_configuration!
  Corvid::TenantContext.reset!
end
