# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# Issue #1240: naming a referral_identifier requires a PRC referral at this
# facility. These tests pin refusal and the controls that must keep working.
class Corvid::ClaimSubmissionReferralMatchTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  include ActiveSupport::Testing::TimeHelpers

  FROZEN_TIME = Time.zone.parse("2001-03-17 12:00:00 UTC")

  TENANT = "tnt_example"
  OTHER_TENANT = "tnt_other_example"
  SERVICE_DATE = Date.new(2001, 3, 17)
  NOT_FOUND = /not found at this facility/i

  setup { travel_to FROZEN_TIME }
  teardown { travel_back }

  %i[submit! mark_submitted!].each do |submission_method|
    test "#{submission_method} refuses an unknown referral identifier" do
      with_tenant(TENANT) do
        claim = saved_claim(facility: "fac_a", referral_identifier: "rf_unknown", patient: "pt_001")
        assert_gate_refused(claim, submission_method, NOT_FOUND)
        assert_equal "draft", claim.reload.status
      end
    end

    test "#{submission_method} refuses when the identifier exists only at another facility" do
      with_tenant(TENANT) do
        other_fac = referral_at("fac_b", "rf_001", patient: "pt_001")
        authorize!(other_fac)
        claim = saved_claim(facility: "fac_a", referral_identifier: "rf_001", patient: "pt_001")
        assert_gate_refused(claim, submission_method, NOT_FOUND)
        assert_equal "draft", claim.reload.status
      end
    end

    test "#{submission_method} refuses when the identifier exists only in another tenant" do
      with_tenant(OTHER_TENANT) do
        referral_at("fac_a", "rf_cross_tenant", patient: "pt_other")
      end
      with_tenant(TENANT) do
        claim = saved_claim(facility: "fac_a", referral_identifier: "rf_cross_tenant", patient: "pt_001")
        assert_gate_refused(claim, submission_method, NOT_FOUND)
      end
    end

    test "#{submission_method} refuses resubmitting a rejected unlinked claim with an unmatched identifier" do
      with_tenant(TENANT) do
        claim = saved_claim(facility: "fac_a", referral_identifier: "rf_resubmit_miss", patient: "pt_001")
        claim.update_columns(status: "rejected", prc_referral_id: nil)
        claim.reload
        assert_nil claim.prc_referral_id

        assert_gate_refused(claim, submission_method, NOT_FOUND)
        assert_equal "rejected", claim.reload.status
        assert_nil claim.submitted_at
      end
    end

    test "#{submission_method} refuses when referral_identifier is changed in memory to an unmatched value" do
      with_tenant(TENANT) do
        referral = referral_at("fac_a", "rf_stale_id", patient: "pt_001")
        authorize!(referral)
        claim = saved_claim(
          facility: "fac_a", referral_identifier: "rf_stale_id", patient: "pt_001"
        )
        claim.referral_identifier = "rf_stale_miss"
        assert_gate_refused(claim, submission_method, NOT_FOUND)
        assert_equal "draft", claim.reload.status
      end
    end

    test "#{submission_method} refuses when facility_identifier is changed in memory away from the linked referral" do
      with_tenant(TENANT) do
        referral = referral_at("fac_a", "rf_stale_fac", patient: "pt_001")
        authorize!(referral)
        claim = saved_claim(
          facility: "fac_a", referral_identifier: "rf_stale_fac", patient: "pt_001"
        )
        claim.facility_identifier = "fac_b"
        assert_gate_refused(claim, submission_method, NOT_FOUND)
        assert_equal "draft", claim.reload.status
      end
    end

    test "#{submission_method} proceeds with no referral identifier" do
      with_tenant(TENANT) do
        claim = saved_claim(facility: "fac_a", referral_identifier: nil, patient: "pt_001")
        assert_gate_succeeds(claim, submission_method)
      end
    end

    test "#{submission_method} proceeds with a blank referral identifier" do
      with_tenant(TENANT) do
        claim = saved_claim(facility: "fac_a", referral_identifier: "", patient: "pt_001")
        assert_gate_succeeds(claim, submission_method)
      end
    end

    test "#{submission_method} proceeds when an authorized referral matches at this facility" do
      with_tenant(TENANT) do
        referral = referral_at("fac_a", "rf_match_ok", patient: "pt_001")
        authorize!(referral)
        claim = saved_claim(
          facility: "fac_a", referral_identifier: "rf_match_ok", patient: "pt_001"
        )
        assert_gate_succeeds(claim, submission_method)
        assert_equal "submitted", claim.reload.status
        refute_nil claim.submitted_at
      end
    end
  end

  private

  def saved_claim(facility:, referral_identifier:, patient:)
    build_claim(
      facility: facility, referral_identifier: referral_identifier, patient: patient
    ).tap(&:save!)
  end

  def build_claim(facility:, referral_identifier:, patient:)
    Corvid::ClaimSubmission.new(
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

  def assert_gate_refused(claim, method, message_pattern)
    submit_calls = track_submit_claim!
    error = assert_raises(Corvid::ClaimSubmission::ReferralNotAuthorized) do
      invoke_submission_gate!(claim, method)
    end
    assert_match message_pattern, error.message
    assert_empty submit_calls, "adapter submit_claim must not run when the referral gate refuses"
  end

  def assert_gate_succeeds(claim, method)
    submit_calls = track_submit_claim!
    invoke_submission_gate!(claim, method)
    if method == :submit!
      refute_empty submit_calls, "submit! must call the adapter"
    else
      assert_empty submit_calls, "mark_submitted! must not call submit_claim"
    end
  end

  def invoke_submission_gate!(claim, method)
    if method == :submit!
      claim.submit!
    else
      claim.mark_submitted!(claim_identifier: "CLM-MATCH-#{SecureRandom.hex(3)}")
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
