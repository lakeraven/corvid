# frozen_string_literal: true

Given("the submission clock is frozen at {string}") do |iso_date|
  travel_to Time.zone.parse("#{iso_date} 12:00:00 UTC")
end

Given("a tenant {string} with facilities {string} and {string}") do |tenant, fac_a, fac_b|
  @tenant = tenant
  @fac_a = fac_a
  @fac_b = fac_b
  @facility = fac_a
  Corvid::TenantContext.current_tenant_identifier = tenant
end

Given("an authorized PRC referral {string} for patient {string} at facility {string}") do |identifier, patient_id, facility|
  @case = Corvid::Case.find_or_create_by!(
    patient_identifier: patient_id,
    facility_identifier: facility
  ) do |kase|
    kase.lifecycle_status = "intake"
  end

  @referral = Corvid::PrcReferral.find_or_initialize_by(
    case: @case,
    referral_identifier: identifier,
    facility_identifier: facility
  )
  if @referral.new_record?
    @referral.save!
    authorize_prc_referral_for_match!(@referral)
  else
    @referral.reload
    authorize_prc_referral_for_match!(@referral) unless @referral.status == "authorized"
  end

  Corvid.adapter.add_referral(
    identifier,
    patient_identifier: patient_id,
    status: "authorized",
    estimated_cost: 5_000,
    service_requested: "TEST"
  )
end

Given("a draft claim at facility {string} for patient {string} naming referral {string}") do |facility, patient, referral_id|
  @claim = Corvid::ClaimSubmission.create!(
    tenant_identifier: @tenant,
    facility_identifier: facility,
    patient_identifier: patient,
    referral_identifier: referral_id,
    claim_type: "professional",
    service_date: Date.new(2001, 3, 17),
    billed_amount: 100.0,
    status: "draft"
  )
end

Given("a draft claim at facility {string} for patient {string} with no referral identifier") do |facility, patient|
  @claim = Corvid::ClaimSubmission.create!(
    tenant_identifier: @tenant,
    facility_identifier: facility,
    patient_identifier: patient,
    referral_identifier: nil,
    claim_type: "professional",
    service_date: Date.new(2001, 3, 17),
    billed_amount: 100.0,
    status: "draft"
  )
end

When("claim submission is attempted") do
  submit_claim_calls = []
  Corvid.adapter.define_singleton_method(:submit_claim) do |data|
    submit_claim_calls << data
    { claim_identifier: "CLM-REF-MATCH-001", status: "accepted" }
  end
  @submit_claim_calls = submit_claim_calls
  @claim_submission = @claim
  @submission_error = nil
  begin
    @claim.submit!
  rescue Corvid::ClaimSubmission::ReferralNotAuthorized => e
    @submission_error = e
  end
end

Then("claim submission should be refused with {string}") do |message|
  assert_kind_of Corvid::ClaimSubmission::ReferralNotAuthorized, @submission_error,
    "expected ReferralNotAuthorized, got #{@submission_error&.class}: #{@submission_error&.message}"
  assert_includes @submission_error.message, message
end

Then("the claim should remain a draft") do
  @claim.reload
  assert_equal "draft", @claim.status
  assert_nil @claim.claim_identifier
  assert_nil @claim.submitted_at
end

Then("the billing adapter should not have received submit_claim") do
  assert_empty @submit_claim_calls
end

def authorize_prc_referral_for_match!(referral)
  return if referral.status == "authorized"

  referral.submit! if referral.may_submit?
  referral.begin_eligibility_review! if referral.may_begin_eligibility_review?
  referral.reload
  checklist_for(referral) do |c|
    c.update!(
      application_complete: true, identity_verified: true, insurance_verified: true,
      residency_verified: true, enrollment_verified: true, clinical_necessity_documented: true
    )
  end
  referral.reload
  referral.request_management_approval! if referral.may_request_management_approval?
  referral.pending_approval_by = "usr_match_gate"
  referral.approve_management! if referral.may_approve_management?
  exhaust_alternate_resources!(referral, date_of_service: Date.new(2001, 3, 17))
  referral.verify_alternate_resources! if referral.may_verify_alternate_resources?
  referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
  exhaust_alternate_resources!(referral, date_of_service: Date.new(2001, 3, 17))
  referral.complete_priority_assignment! if referral.may_complete_priority_assignment?
  referral.authorize! if referral.may_authorize?
  assert_equal "authorized", referral.reload.status
end
