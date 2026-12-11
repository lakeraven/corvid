# frozen_string_literal: true

require "test_helper"

class Corvid::ClaimStatusServiceTest < ActiveSupport::TestCase
  TENANT_A = "tnt_claim_st_a"
  TENANT_B = "tnt_claim_st_b"
  FACILITY_A = "fac_claim_st_a"
  FACILITY_B = "fac_claim_st_b"
  POLL_AT = Time.zone.parse("2025-08-01 10:00:00 UTC")

  class RecordingAdapter < Corvid::Billing::MockClearinghouseAdapter
    attr_reader :check_calls

    def initialize
      super
      @check_calls = []
    end

    def check_status(claim_identifier)
      @check_calls << claim_identifier
      super
    end
  end

  class HashReturningAdapter
    def check_status(_claim_identifier)
      { status: "accepted" }
    end
  end

  class UnavailableAdapter
    def check_status(_claim_identifier)
      Corvid::Billing::ClaimStatusReport.unavailable
    end
  end

  setup do
    @adapter = RecordingAdapter.new
    Corvid::TenantContext.reset!
  end

  teardown do
    Corvid::TenantContext.reset!
  end

  # -- constructor -----------------------------------------------------------

  test "blank tenant raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::ClaimStatusService.new(tenant: "", adapter: @adapter)
    end
  end

  test "nil adapter raises ArgumentError" do
    assert_raises(ArgumentError) do
      Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: nil)
    end
  end

  # -- cross-tenant / facility -----------------------------------------------

  test "check raises CrossTenantAccessError for another tenant without adapter call" do
    claim = nil
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A)
    end
    service = Corvid::ClaimStatusService.new(tenant: TENANT_B, adapter: @adapter)

    assert_raises(Corvid::CrossTenantAccessError) { service.check(claim) }
    assert_empty @adapter.check_calls
  end

  test "check raises CrossTenantAccessError for another facility when service is facility scoped" do
    claim = nil
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_B)
    end
    service = Corvid::ClaimStatusService.new(
      tenant: TENANT_A, facility: FACILITY_A, adapter: @adapter
    )

    assert_raises(Corvid::CrossTenantAccessError) { service.check(claim) }
    assert_empty @adapter.check_calls
  end

  # -- skipped ----------------------------------------------------------------

  test "draft claim is skipped without adapter call" do
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, status: "draft")
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :skipped, outcome.kind
      assert_equal claim.id, outcome.claim.id
      assert_empty @adapter.check_calls
      assert_nil claim.reload.last_checked_at
    end
  end

  test "blank claim_identifier is skipped without adapter call" do
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: nil, status: "submitted")
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :skipped, outcome.kind
      assert_empty @adapter.check_calls
    end
  end

  # -- accepted ---------------------------------------------------------------

  test "found accepted updates status and logs completed claim_status transaction" do
    @adapter.register_claim("CLM-ACC-001", status: "accepted")
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: "CLM-ACC-001")
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :updated, outcome.kind
        claim.reload
        assert_equal "accepted", claim.status
        assert_equal POLL_AT, claim.last_checked_at

        txn = billing_txn_for(claim, status: "completed")
        refute_nil txn
        assert_equal "claim_status", txn.transaction_type
        assert_equal claim.claim_identifier, txn.reference_identifier
      end
    end
  end

  # -- pending ----------------------------------------------------------------

  test "found pending leaves submitted status sets last_checked_at and logs completed txn" do
    @adapter.register_claim("CLM-PND-001", status: "pending")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PND-001", status: "submitted"
      )
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)
        assert_equal :unchanged, outcome.kind
        claim.reload
        assert_equal "submitted", claim.status
        assert_equal POLL_AT, claim.last_checked_at
        refute_nil billing_txn_for(claim, status: "completed")
      end
    end
  end

  test "found pending leaves accepted status unchanged" do
    @adapter.register_claim("CLM-PND-002", status: "pending")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PND-002", status: "accepted"
      )
      service = service_for(TENANT_A)

      outcome = service.check(claim)
      assert_equal :unchanged, outcome.kind
      assert_equal "accepted", claim.reload.status
    end
  end

  # -- rejected / denied ------------------------------------------------------

  test "found rejected updates status and outcome reason echoes report" do
    @adapter.register_claim("CLM-REJ-001", status: "rejected", reason: "syn_invalid_member")
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: "CLM-REJ-001")
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :updated, outcome.kind
      assert_equal "syn_invalid_member", outcome.reason
      assert_equal "rejected", claim.reload.status
    end
  end

  test "found denied updates status" do
    @adapter.register_claim("CLM-DEN-001", status: "denied", reason: "syn_not_covered")
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: "CLM-DEN-001")
      service = service_for(TENANT_A)

      outcome = service.check(claim)
      assert_equal :updated, outcome.kind
      assert_equal "denied", claim.reload.status
    end
  end

  # -- paid -------------------------------------------------------------------

  test "found paid with cents updates row and payment fields" do
    paid_on = Date.new(2025, 7, 15)
    @adapter.register_claim(
      "CLM-PAY-001",
      status: "paid",
      paid_amount_cents: 12_000,
      adjustment_amount_cents: 4_000,
      paid_date: paid_on
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PAY-001", status: "accepted"
      )
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :updated, outcome.kind
      claim.reload
      assert_equal "paid", claim.status
      assert_equal 12_000, claim.paid_amount_cents
      assert_equal 4_000, claim.adjustment_amount_cents
      assert_equal paid_on, claim.paid_date
    end
  end

  test "found paid without paid_amount_cents is needs_review and leaves row unchanged" do
    @adapter.register_claim("CLM-PAY-002", status: "paid", paid_amount_cents: nil)
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PAY-002", status: "accepted"
      )
      prior_checked = 2.days.ago
      claim.update_columns(last_checked_at: prior_checked, status: "accepted")
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :needs_review, outcome.kind
      claim.reload
      assert_equal "accepted", claim.status
      assert_equal prior_checked.to_i, claim.last_checked_at.to_i
      refute_nil billing_txn_for(claim, status: "failed")
    end
  end

  # -- not_found --------------------------------------------------------------

  test "not_found leaves row including last_checked_at and logs failed txn" do
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: "CLM-NF-001")
      prior_checked = 3.hours.ago
      claim.update_columns(last_checked_at: prior_checked)
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :not_found, outcome.kind
      assert_equal "Claim not found", outcome.error
      claim.reload
      assert_equal prior_checked.to_i, claim.last_checked_at.to_i
      txn = billing_txn_for(claim, status: "failed")
      assert_equal "Claim not found", txn.error_message
    end
  end

  # -- unavailable / adapter errors -------------------------------------------

  test "unavailable report yields retry without changing row" do
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: "CLM-UNAV-001")
      service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: UnavailableAdapter.new)
      outcome = service.check(claim)

      assert_equal :retry, outcome.kind
      assert_equal "submitted", claim.reload.status
      assert_includes Corvid::ClaimSubmission.needs_status_check(1.hour), claim
      txn = billing_txn_for(claim, status: "failed")
      refute_nil txn.error_message
    end
  end

  test "adapter Timeout::Error yields retry and failed txn without exception message text" do
    @adapter.fail_with("CLM-TO-001", Timeout::Error.new("synthetic timeout detail"))
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: "CLM-TO-001")
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :retry, outcome.kind
      txn = billing_txn_for(claim, status: "failed")
      refute_includes txn.error_message.to_s, "synthetic timeout detail"
    end
  end

  test "adapter StandardError yields retry" do
    @adapter.fail_with("CLM-ERR-001", RuntimeError.new("synthetic boom"))
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: "CLM-ERR-001")
      service = service_for(TENANT_A)

      outcome = service.check(claim)
      assert_equal :retry, outcome.kind
    end
  end

  # -- invalid adapter payload ------------------------------------------------

  test "non ClaimStatusReport response is needs_review with failed txn" do
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: "CLM-BAD-001")
      service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: HashReturningAdapter.new)

      outcome = service.check(claim)

      assert_equal :needs_review, outcome.kind
      assert_equal "submitted", claim.reload.status
      refute_nil billing_txn_for(claim, status: "failed")
    end
  end

  # -- PRC-linked sent claim --------------------------------------------------

  test "PRC-linked submitted sent claim can move to accepted without submission gate" do
    @adapter.register_claim("CLM-PRC-ST", status: "accepted")
    with_tenant(TENANT_A) do
      claim = linked_claim_sent_with_stored_status!("REF-PRC-ST", "CLM-PRC-ST", "submitted")
      service = service_for(TENANT_A)
      assert_nothing_raised { service.check(claim) }
      assert_equal "accepted", claim.reload.status
    end
  end

  test "PRC-linked sent claim with error status is skipped without adapter call" do
    with_tenant(TENANT_A) do
      claim = linked_claim_sent_with_stored_status!("REF-PRC-ERR", "CLM-PRC-ERR", "error")
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :skipped, outcome.kind
      assert_empty @adapter.check_calls
    end
  end

  # -- check_all --------------------------------------------------------------

  test "check_all continues after one claim raises and skips recently checked" do
    @adapter.register_claim("CLM-ALL-1", status: "accepted")
    @adapter.fail_with("CLM-ALL-2", Timeout::Error)
    @adapter.register_claim("CLM-ALL-3", status: "accepted")
    @adapter.register_claim("CLM-ALL-SKIP", status: "accepted")

    with_tenant(TENANT_A) do
      travel_to POLL_AT do
        build_claim(
          tenant: TENANT_A, facility: FACILITY_A,
          claim_identifier: "CLM-ALL-1", status: "submitted",
          last_checked_at: nil
        )
        build_claim(
          tenant: TENANT_A, facility: FACILITY_A,
          claim_identifier: "CLM-ALL-2", status: "submitted",
          last_checked_at: nil
        )
        build_claim(
          tenant: TENANT_A, facility: FACILITY_A,
          claim_identifier: "CLM-ALL-3", status: "submitted",
          last_checked_at: nil
        )
        recent_checked_at = POLL_AT - 10.minutes
        skipped_recent = build_claim(
          tenant: TENANT_A, facility: FACILITY_A,
          claim_identifier: "CLM-ALL-SKIP", status: "submitted",
          last_checked_at: recent_checked_at
        )

        service = service_for(TENANT_A)
        outcomes = service.check_all(max_age: 1.hour)

        by_id = outcomes.index_by { |o| o.claim.claim_identifier }
        assert_equal :updated, by_id["CLM-ALL-1"].kind
        assert_equal :retry, by_id["CLM-ALL-2"].kind
        assert_equal :updated, by_id["CLM-ALL-3"].kind
        refute outcomes.map(&:claim).include?(skipped_recent)
        assert_equal recent_checked_at.to_i, skipped_recent.reload.last_checked_at.to_i
      end
    end
  end

  private

  def service_for(tenant, facility: nil)
    Corvid::ClaimStatusService.new(tenant: tenant, facility: facility, adapter: @adapter)
  end

  def build_claim(tenant:, facility:, claim_identifier: "CLM-DEF-001", status: "submitted", **attrs)
    defaults = {
      patient_identifier: "pt_#{claim_identifier}",
      claim_type: "professional",
      status: status,
      billed_amount_cents: 50_000,
      submitted_at: 2.days.ago
    }
    Corvid::ClaimSubmission.create!(defaults.merge(
      tenant_identifier: tenant,
      facility_identifier: facility,
      claim_identifier: claim_identifier,
      **attrs
    ))
  end

  def billing_txn_for(claim, status:)
    Corvid::BillingTransaction.unscoped.find_by(
      tenant_identifier: claim.tenant_identifier,
      transaction_type: "claim_status",
      reference_identifier: claim.claim_identifier,
      status: status
    )
  end

  def referral_at(identifier)
    kase = Corvid::Case.create!(
      patient_identifier: "pt_#{identifier}",
      facility_identifier: FACILITY_A
    )
    Corvid::PrcReferral.create!(
      case: kase,
      referral_identifier: identifier,
      facility_identifier: FACILITY_A,
      tenant_identifier: TENANT_A
    )
  end

  def authorize!(referral)
    referral.submit!
    referral.begin_eligibility_review!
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
    referral.pending_approval_by = "usr_other"
    referral.approve_management!
    exhaust_alternate_resources!(referral)
    referral.verify_alternate_resources!
    referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
    referral.complete_priority_assignment!
    referral.authorize! if referral.may_authorize?
    referral.reload
  end

  def linked_claim_sent_with_stored_status!(referral_identifier, claim_identifier, stored_status)
    referral = referral_at(referral_identifier)
    patient = referral.case.patient_identifier
    authorize!(referral)
    claim = Corvid::ClaimSubmission.new(
      tenant_identifier: TENANT_A,
      facility_identifier: FACILITY_A,
      patient_identifier: patient,
      referral_identifier: referral_identifier,
      claim_type: "professional",
      service_date: Date.new(2025, 6, 15),
      billed_amount: 100.0,
      status: "draft"
    )
    claim.save!
    claim.update_columns(
      status: stored_status,
      claim_identifier: claim_identifier,
      submitted_at: POLL_AT - 1.hour
    )
    claim.reload
  end
end
