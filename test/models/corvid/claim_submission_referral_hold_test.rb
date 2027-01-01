# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# Issue #1240: hold unsent claims that name an unresolved referral, and refuse
# submission when referral data drifts between the authorization and alternate-
# resource gates.
class Corvid::ClaimSubmissionReferralHoldTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  include ActiveSupport::Testing::TimeHelpers

  FROZEN_TIME = Time.zone.parse("2001-03-17 12:00:00 UTC")

  TENANT = "tnt_example"
  SERVICE_DATE = Date.new(2001, 3, 17)

  setup { travel_to FROZEN_TIME }
  teardown { travel_back }

  # --- defect A: referral drifts between gates --------------------------------

  %i[submit! mark_submitted!].each do |submission_method|
    test "#{submission_method} refuses when referral moves after authorization gate" do
      with_tenant(TENANT) do
        referral = referral_at("fac_a", "rf_hold_race", patient: "pt_001")
        authorize!(referral)
        claim = saved_claim(
          facility: "fac_a", referral_identifier: "rf_hold_race", patient: "pt_001"
        )
        assert_equal referral.id, claim.prc_referral_id, "precondition: linked at fac_a"

        stub_verify_eligibility_unreadable!
        install_authorization_gate_race!(claim, referral)

        submit_calls = track_submit_claim!
        assert_raises(Corvid::ClaimSubmission::AlternateResourcesNotCurrent) do
          invoke_submission_gate!(claim, submission_method)
        end
        assert_empty submit_calls, "adapter submit_claim must not run when gates refuse"
        assert_equal "draft", claim.reload.status
        assert_nil claim.submitted_at
      end
    end
  end

  # --- defect B: plain saves bypass referral match on unsent rows -------------

  %w[submitted accepted paid rejected denied appealed].each do |target_status|
    test "unmatched draft claim cannot reach #{target_status} without submission gate" do
      with_tenant(TENANT) do
        claim = saved_claim(facility: "fac_a", referral_identifier: "rf_hold_unknown", patient: "pt_001")
        assert_nil claim.prc_referral_id, "precondition: unknown identifier"

        refute claim.update(status: target_status)
        assert_predicate claim.errors[:status], :present?
        assert_equal "draft", claim.reload.status
      end
    end
  end

  test "unmatched draft claim cannot reach sent when identifier exists only at another facility" do
    with_tenant(TENANT) do
      other_fac = referral_at("fac_b", "rf_hold_other_fac", patient: "pt_001")
      authorize!(other_fac)
      claim = saved_claim(
        facility: "fac_a", referral_identifier: "rf_hold_other_fac", patient: "pt_001"
      )
      assert_nil claim.prc_referral_id, "precondition: no match at fac_a"

      refute claim.update(status: "paid")
      assert_predicate claim.errors[:status], :present?
      assert_equal "draft", claim.reload.status
    end
  end

  %w[submitted accepted paid rejected denied appealed].each do |target_status|
    test "unmatched error claim cannot reach #{target_status} without submission gate" do
      with_tenant(TENANT) do
        claim = saved_claim(facility: "fac_a", referral_identifier: "rf_hold_err_miss", patient: "pt_001")
        claim.update_column(:status, "error")
        assert_nil claim.prc_referral_id

        refute claim.update(status: target_status)
        assert_predicate claim.errors[:status], :present?
        assert_equal "error", claim.reload.status
      end
    end
  end

  test "unmatched draft claim cannot set claim_identifier via plain save" do
    with_tenant(TENANT) do
      claim = saved_claim(facility: "fac_a", referral_identifier: "rf_hold_no_plain_id", patient: "pt_001")

      refute claim.update(claim_identifier: "CLM-HOLD-PLAIN")
      assert_predicate claim.errors[:claim_identifier], :present?
      assert_nil claim.reload.claim_identifier
    end
  end

  test "unmatched error claim cannot set submitted_at via plain save" do
    with_tenant(TENANT) do
      claim = saved_claim(facility: "fac_a", referral_identifier: "rf_hold_no_plain_stamp", patient: "pt_001")
      claim.update_column(:status, "error")

      refute claim.update(submitted_at: 1.hour.ago)
      assert_predicate claim.errors[:submitted_at], :present?
      assert_nil claim.reload.submitted_at
    end
  end

  test "unmatched draft claim cannot be paid via mark_paid!" do
    with_tenant(TENANT) do
      claim = saved_claim(facility: "fac_a", referral_identifier: "rf_hold_mark_paid", patient: "pt_001")

      assert_raises(ActiveRecord::RecordInvalid) { claim.mark_paid!(paid_amount: 100.0) }
      refute_equal "paid", claim.reload.status
    end
  end

  test "blanking referral_identifier in the same save does not bypass the hold" do
    with_tenant(TENANT) do
      claim = saved_claim(facility: "fac_a", referral_identifier: "rf_hold_unlink_bypass", patient: "pt_001")

      refute claim.update(status: "paid", referral_identifier: nil)
      assert claim.errors[:status].present? || claim.errors[:referral_identifier].present?
      claim.reload
      assert_equal "draft", claim.status
      assert_equal "rf_hold_unlink_bypass", claim.referral_identifier
    end
  end

  # --- controls that must keep working on current code ------------------------

  test "draft claim with no referral identifier can still be plain-saved to sent statuses" do
    with_tenant(TENANT) do
      claim = saved_claim(facility: "fac_a", referral_identifier: nil, patient: "pt_001")

      assert claim.update(status: "paid", paid_amount: 50.0)
      assert_equal "paid", claim.reload.status
    end
  end

  test "creating an unmatched claim already submitted remains allowed" do
    with_tenant(TENANT) do
      claim = Corvid::ClaimSubmission.create!(
        tenant_identifier: TENANT,
        facility_identifier: "fac_a",
        patient_identifier: "pt_001",
        referral_identifier: "rf_hold_historical_miss",
        claim_type: "professional",
        service_date: SERVICE_DATE,
        billed_amount: 100.0,
        status: "submitted",
        claim_identifier: "CLM-HOLD-HIST"
      )

      assert claim.persisted?
      assert_nil claim.prc_referral_id
      assert_equal "submitted", claim.status
    end
  end

  test "sent unlinked claim with unmatched identifier can still be polled edited and paid" do
    with_tenant(TENANT) do
      claim = saved_claim(facility: "fac_a", referral_identifier: "rf_hold_sent_orphan", patient: "pt_001")
      assert_nil claim.prc_referral_id
      claim.update_columns(
        status: "submitted",
        claim_identifier: "CLM-HOLD-ORPHAN",
        submitted_at: 1.hour.ago
      )
      claim.reload

      Corvid.adapter.add_claim("CLM-HOLD-ORPHAN", { status: "accepted" })
      assert_nothing_raised { claim.check_status! }
      assert_equal "accepted", claim.reload.status

      assert_nothing_raised { claim.update!(billed_amount: 101.0) }
      assert_equal 101.0, claim.reload.billed_amount.to_f

      assert_nothing_raised { claim.mark_paid!(paid_amount: 80.0) }
      assert_equal "paid", claim.reload.status
      assert_nil claim.prc_referral_id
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

  def install_authorization_gate_race!(claim, referral)
    claim.singleton_class.class_eval do
      alias_method :__orig_enforce_referral_authorization_gate!, :enforce_referral_authorization_gate!
      define_method(:enforce_referral_authorization_gate!) do
        __orig_enforce_referral_authorization_gate!
        referral.update_columns(facility_identifier: "fac_b")
        check = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
        check.update_columns(checked_at: 31.days.ago)
      end
    end
  end

  def stub_verify_eligibility_unreadable!
    Corvid.adapter.define_singleton_method(:verify_eligibility) { |_pid, _type| nil }
  end

  def invoke_submission_gate!(claim, method)
    if method == :submit!
      claim.submit!
    else
      claim.mark_submitted!(claim_identifier: "CLM-HOLD-#{SecureRandom.hex(3)}")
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
