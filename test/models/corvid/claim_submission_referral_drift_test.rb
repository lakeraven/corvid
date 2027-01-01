# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# Issue #1240: the referral gate decides on the claim's current identifier,
# facility and patient, including unsaved changes. A stale or directly
# assigned prc_referral must not open the gate.
class Corvid::ClaimSubmissionReferralDriftTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  include ActiveSupport::Testing::TimeHelpers

  FROZEN_TIME = Time.zone.parse("2001-03-17 12:00:00 UTC")

  TENANT = "tnt_example"
  SERVICE_DATE = Date.new(2001, 3, 17)

  setup { travel_to FROZEN_TIME }
  teardown { travel_back }

  %i[submit! mark_submitted!].each do |submission_method|
    test "#{submission_method} refuses an in-memory patient_identifier change on a linked authorized referral" do
      with_tenant(TENANT) do
        referral = referral_at("fac_a", "rf_patient_drift", patient: "pt_001")
        authorize!(referral)
        claim = saved_claim(
          facility: "fac_a", referral_identifier: "rf_patient_drift", patient: "pt_001"
        )
        assert_equal referral.id, claim.prc_referral_id, "precondition: claim linked"

        claim.patient_identifier = "pt_002"
        assert_gate_refused(claim, submission_method)
        assert_equal "draft", claim.reload.status
        assert_equal "pt_001", claim.patient_identifier
      end
    end

    test "#{submission_method} refuses an assigned prc_referral that does not match the named identifier" do
      with_tenant(TENANT) do
        referral = referral_at("fac_a", "rf_assigned_ok", patient: "pt_001")
        authorize!(referral)
        claim = saved_claim(
          facility: "fac_a", referral_identifier: "rf_assigned_miss", patient: "pt_001"
        )
        assert_nil claim.prc_referral_id, "precondition: named identifier did not resolve"

        claim.prc_referral = referral
        assert_gate_refused(claim, submission_method, /not found at this facility/i)
        assert_equal "draft", claim.reload.status
        assert_nil claim.prc_referral_id
      end
    end
  end

  private

  def saved_claim(facility:, referral_identifier:, patient:)
    Corvid::ClaimSubmission.create!(
      tenant_identifier: TENANT,
      facility_identifier: facility,
      patient_identifier: patient,
      referral_identifier: referral_identifier,
      claim_type: "professional",
      service_date: SERVICE_DATE,
      billed_amount: 100.0,
      status: "draft"
    )
  end

  def referral_at(facility, identifier, patient:)
    kase = Corvid::Case.find_or_create_by!(
      patient_identifier: patient,
      facility_identifier: facility
    ) do |row|
      row.lifecycle_status = "intake"
    end
    create_prc_referral_row(
      kase: kase, referral_identifier: identifier, facility_identifier: facility
    )
  end

  def authorize!(referral)
    referral.submit!
    referral.begin_eligibility_review!
    referral.reload
    checklist = referral.eligibility_checklist
    Corvid::EligibilityChecklist::NON_APPROVAL_ITEMS.each do |item|
      fields = Corvid::EligibilityChecklist::ITEM_FIELDS.fetch(item)
      kwargs = {}
      kwargs[:source] = "test_fixture" if fields.key?(:source)
      kwargs[:by] = "usr_submitter" if fields.key?(:by)
      checklist.verify_item!(item, **kwargs)
    end
    referral.reload
    referral.request_management_approval!
    referral.pending_approval_by = "usr_other_approver"
    referral.approve_management!
    referral.reload
    exhaust_alternate_resources!(referral, date_of_service: SERVICE_DATE)
    referral.verify_alternate_resources!
    referral.reload
    exhaust_alternate_resources!(referral, date_of_service: SERVICE_DATE)
    referral.complete_priority_assignment!
    referral.reload
    referral.authorize! if referral.may_authorize? && !referral.committee_review?
    referral.reload
  end

  def assert_gate_refused(claim, method, message_pattern = nil)
    submit_calls = track_submit_claim!
    error = assert_raises(Corvid::ClaimSubmission::ReferralNotAuthorized) do
      invoke_submission_gate!(claim, method)
    end
    assert_match message_pattern, error.message if message_pattern
    assert_empty submit_calls, "adapter submit_claim must not run when the referral gate refuses"
  end

  def invoke_submission_gate!(claim, method)
    if method == :submit!
      claim.submit!
    else
      claim.mark_submitted!(claim_identifier: "CLM-DRIFT-#{SecureRandom.hex(3)}")
    end
  end

  def track_submit_claim!
    calls = []
    Corvid.adapter.define_singleton_method(:submit_claim) do |data|
      calls << data
      { claim_identifier: "CLM-ADAPTER-#{SecureRandom.hex(3)}", status: "accepted" }
    end
    calls
  end
end
