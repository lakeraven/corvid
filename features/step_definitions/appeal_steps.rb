# frozen_string_literal: true

# Steps for features/prc/reconsideration_appeals.feature (corvid#487).
# Synthetic identifiers only.

World(ActiveSupport::Testing::TimeHelpers)

# The scenarios are dated in 2027; a request or decision cannot be in the future.
Before("@reconsideration_appeals") do
  travel_to Time.utc(2027, 6, 1)
end

After("@reconsideration_appeals") do
  travel_back
  Corvid::AppealDecision.unscoped.delete_all if Corvid.const_defined?(:AppealDecision, false)
  Corvid::Appeal.unscoped.delete_all if Corvid.const_defined?(:Appeal, false)
end

def appeal_tenant
  @appeal_tenant ||= "tnt_487_feat"
end

def appeal_facility
  "fac_487_feat"
end

def appeal_staff
  "staff_487_feat"
end

def appeal_decider
  "staff_487_dir_feat"
end

def with_appeal_tenant(&block)
  Corvid::TenantContext.with_tenant(appeal_tenant, &block)
end

def build_denied_referral_for_appeals
  with_appeal_tenant do
    kase = Corvid::Case.create!(patient_identifier: "pt_487_feat", facility_identifier: appeal_facility)
    Corvid::PrcReferral.create!(
      case: kase,
      referral_identifier: "rf_487_feat",
      facility_identifier: appeal_facility,
      status: "denied"
    )
  end
end

Given("a denied referral whose denial notice was received on {int}-{int}-{int}") do |y, m, d|
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = appeal_tenant
  @referral = build_denied_referral_for_appeals
  @prior_notice_received_on = Date.new(y, m, d)
end

Given("a denied referral whose denial notice receipt date is not recorded") do
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = appeal_tenant
  @referral = build_denied_referral_for_appeals
  @prior_notice_received_on = nil
end

Given("a denied referral with an affirmed Area appeal and notice received on {int}-{int}-{int}") do |y, m, d|
  step "a denied referral whose denial notice was received on 2027-02-01"
  with_appeal_tenant do
    area = Corvid::Appeal.request!(
      @referral,
      received_on: Date.new(2027, 3, 10),
      prior_notice_received_on: Date.new(2027, 2, 1),
      recorded_by_identifier: appeal_staff,
      new_information: false
    )
    @area_decision = area.decide!(
      outcome: "affirmed",
      decided_on: Date.new(2027, 3, 15),
      decided_by_identifier: appeal_decider
    )
    @notice_received_on = Date.new(y, m, d)
    @decision_notice = @area_decision.notice(received_on: @notice_received_on)
  end
end

Given("a denied referral with an open Director appeal") do
  step "a denied referral whose denial notice was received on 2027-02-01"
  with_appeal_tenant do
    area = Corvid::Appeal.request!(
      @referral,
      received_on: Date.new(2027, 3, 10),
      prior_notice_received_on: Date.new(2027, 2, 1),
      recorded_by_identifier: appeal_staff,
      new_information: false
    )
    area.decide!(outcome: "affirmed", decided_on: Date.new(2027, 3, 15), decided_by_identifier: appeal_decider)
    @director_appeal = Corvid::Appeal.request!(
      @referral,
      received_on: Date.new(2027, 4, 10),
      prior_notice_received_on: Date.new(2027, 4, 1),
      recorded_by_identifier: appeal_staff,
      new_information: false
    )
  end
end

When("the applicant asks for review on {int}-{int}-{int} with new information") do |y, m, d|
  with_appeal_tenant do
    @appeal = Corvid::Appeal.request!(
      @referral,
      received_on: Date.new(y, m, d),
      prior_notice_received_on: @prior_notice_received_on,
      recorded_by_identifier: appeal_staff,
      new_information: true
    )
  end
end

When("the applicant asks for review without new information") do
  with_appeal_tenant do
    @appeal = Corvid::Appeal.request!(
      @referral,
      received_on: Date.new(2027, 2, 20),
      prior_notice_received_on: @prior_notice_received_on,
      recorded_by_identifier: appeal_staff,
      new_information: false
    )
  end
end

When("the applicant asks for review") do
  with_appeal_tenant do
    @appeal = Corvid::Appeal.request!(
      @referral,
      received_on: Date.new(2027, 2, 20),
      prior_notice_received_on: @prior_notice_received_on,
      recorded_by_identifier: appeal_staff,
      new_information: false
    )
  end
end

When("the Director appeal is decided with outcome affirmed") do
  with_appeal_tenant do
    @director_decision = @director_appeal.decide!(
      outcome: "affirmed",
      decided_on: Date.new(2027, 4, 20),
      decided_by_identifier: appeal_decider
    )
    @decision_notice = @director_decision.notice_text
  end
end

Then("a reconsideration is opened with deadline {int}-{int}-{int}") do |y, m, d|
  assert_equal "reconsideration", @appeal.level
  assert_equal Date.new(y, m, d), @appeal.deadline_on
end

Then("an Area appeal is opened") do
  assert_equal "area_appeal", @appeal.level
end

Then("the decision notice names a Director appeal with a deadline of {int}-{int}-{int}") do |y, m, d|
  text = @decision_notice.is_a?(Hash) ? @decision_notice.values.join(" ") : @decision_notice.to_s
  assert_includes text, "Director"
  assert_includes text, "Deadline: #{Date.new(y, m, d)}"
end

Then("the request is accepted and its deadline is {string}") do |expected_status|
  refute_nil @appeal
  normalized = expected_status == "could not determine" ? "could_not_determine" : expected_status
  assert_equal normalized, @appeal.deadline_status
  assert_nil @appeal.deadline_on if normalized == "could_not_determine"
end

Then("the notice offers no further appeal") do
  text = @decision_notice.to_s
  assert_includes text, "final"
  refute_match(/Deadline:/i, text)
  assert_nil @director_decision.next_level
end
