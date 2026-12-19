# frozen_string_literal: true

# Steps for features/prc/referral_follow_up_requests.feature (corvid#960).
# Synthetic identifiers only. Scenarios are not transaction-wrapped, so rows a
# scenario writes are removed afterwards: the referral foreign key would
# otherwise block the shared clean_corvid_tables! sweep.

FOLLOW_UP_REFERRAL_ID = "ref_960_a"
FOLLOW_UP_FACILITY = "fac_960"

After("@referral_follow_up_requests") do
  Corvid::ReferralFollowUpRequest.unscoped.delete_all if Corvid.const_defined?(:ReferralFollowUpRequest, false)
end

def follow_up_submit(tenant: @follow_up_tenant, **overrides)
  args = {
    referral_identifier: FOLLOW_UP_REFERRAL_ID, provider_identifier: "pr_960_treating",
    entered_by_identifier: "staff_960", service_codes: [ "99214" ], diagnosis_codes: [ "C50.911" ],
    urgency: "urgent", submitted_at: Time.utc(2026, 3, 2, 15)
  }.merge(overrides)
  @follow_up_result = Corvid::ReferralFollowUpRequestService.new(tenant: tenant).submit(**args)
end

def follow_up_referral_snapshot
  Corvid::PrcReferral.unscoped.find(@follow_up_referral.id).attributes
end

Given("an authorized referral in tenant {string} whose care team includes provider {string}") do |tenant, provider|
  @follow_up_tenant = tenant
  Corvid::TenantContext.reset!
  Corvid::TenantContext.with_tenant(tenant) do
    team = Corvid::CareTeam.create!(name: "Team 960", facility_identifier: FOLLOW_UP_FACILITY)
    team.add_member!(role: "treating_provider", practitioner_identifier: provider)
    @follow_up_case = Corvid::Case.create!(patient_identifier: "pt_960_a", facility_identifier: FOLLOW_UP_FACILITY,
                                           care_team: team)
    @follow_up_referral = Corvid::PrcReferral.create!(
      case: @follow_up_case, referral_identifier: FOLLOW_UP_REFERRAL_ID,
      facility_identifier: FOLLOW_UP_FACILITY, status: "authorized"
    )
  end
  @follow_up_referral_before = follow_up_referral_snapshot
end

Given("the referral's case has no care team") do
  Corvid::TenantContext.with_tenant(@follow_up_tenant) do
    @follow_up_case.update!(care_team: nil)
  end
end

Given("provider {string} joins the referral's care team only from tomorrow") do |provider|
  Corvid::TenantContext.with_tenant(@follow_up_tenant) do
    @follow_up_case.care_team.add_member!(role: "treating_provider", practitioner_identifier: provider,
                                          start_date: Date.current + 1)
  end
end

When("staff in tenant {string} enter a follow-up request for provider {string} with diagnosis {string} on the same referral identifier") do |tenant, provider, diagnosis|
  follow_up_submit(tenant: tenant, provider_identifier: provider, diagnosis_codes: [ diagnosis ])
end

When("staff {string} enter a follow-up request for provider {string} with diagnosis {string} and service {string}") do |staff, provider, diagnosis, service|
  follow_up_submit(entered_by_identifier: staff, provider_identifier: provider,
                   diagnosis_codes: [ diagnosis ], service_codes: [ service ])
end

When("staff in tenant {string} enter a follow-up request for provider {string} on the same referral identifier") do |tenant, provider|
  follow_up_submit(tenant: tenant, provider_identifier: provider)
end

When("staff {string} enter a follow-up request for provider {string} with diagnoses {string} and services {string}") do |staff, provider, diagnoses, services|
  follow_up_submit(entered_by_identifier: staff, provider_identifier: provider,
                   diagnosis_codes: diagnoses.split(","), service_codes: services.split(","))
end

Then("the follow-up request is submitted") do
  assert_equal :submitted, @follow_up_result.outcome,
               "expected submitted, got #{@follow_up_result.outcome.inspect}/#{@follow_up_result.reason.inspect}"
  assert @follow_up_result.request.persisted?
end

Then("the follow-up request is saved against the referral") do
  saved = Corvid::ReferralFollowUpRequest.unscoped.where(prc_referral_id: @follow_up_referral.id).to_a
  assert_equal [ @follow_up_result.request.id ], saved.map(&:id)
  request = saved.first
  assert_equal @follow_up_tenant, request.tenant_identifier
  assert_equal "staff_entry", request.source
  assert_equal "pr_960_treating", request.requesting_provider_identifier
  assert_equal "staff_960", request.entered_by_identifier
  assert_equal "C50.911", Corvid.vault_text_gateway.fetch(request.diagnosis_codes_token)
  assert_equal "99214", Corvid.vault_text_gateway.fetch(request.service_codes_token)
end

Then("no column of the saved follow-up request holds {string}, {string}, {string} or {string}") do |*codes|
  saved = Corvid::ReferralFollowUpRequest.unscoped.find(@follow_up_result.request.id)
  values = saved.attributes.values.map(&:to_s)
  codes.each do |code|
    assert values.none? { |v| v.include?(code) }, "#{code} must not appear in any stored column"
  end
end

Then("the saved diagnosis codes read back from the vault as {string}") do |text|
  saved = Corvid::ReferralFollowUpRequest.unscoped.find(@follow_up_result.request.id)
  assert_equal text, Corvid.vault_text_gateway.fetch(saved.diagnosis_codes_token)
end

Then("the saved service codes read back from the vault as {string}") do |text|
  saved = Corvid::ReferralFollowUpRequest.unscoped.find(@follow_up_result.request.id)
  assert_equal text, Corvid.vault_text_gateway.fetch(saved.service_codes_token)
end

Then("the referral status is unchanged by the follow-up request") do
  after = follow_up_referral_snapshot
  assert_equal "authorized", after["status"]
  assert_equal @follow_up_referral_before, after
end

Then("the follow-up request is determined no because {string}") do |reason|
  assert_equal :determined_no, @follow_up_result.outcome
  assert_equal reason.to_sym, @follow_up_result.reason
  assert_nil @follow_up_result.request
end

Then("the follow-up request could not be determined because {string}") do |reason|
  assert_equal :could_not_determine, @follow_up_result.outcome
  assert_equal reason.to_sym, @follow_up_result.reason
  assert_nil @follow_up_result.request
end

Then("no follow-up request is saved") do
  assert_equal 0, Corvid::ReferralFollowUpRequest.unscoped.count
  assert_equal @follow_up_referral_before, follow_up_referral_snapshot
end
