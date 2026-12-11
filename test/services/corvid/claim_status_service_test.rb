# frozen_string_literal: true

require "test_helper"

class Corvid::ClaimStatusServiceTest < ActiveSupport::TestCase
  PostWriteReloadFailGuard = Module.new do
    def reload
      guard_id = Thread.current[:corvid_claim_reload_fail_id]
      if guard_id && id == guard_id
        raise ActiveRecord::StatementInvalid, "PG::SyntheticFailure: synthetic post-write reload"
      end

      super()
    end
  end

  unless Corvid::ClaimSubmission.ancestors.include?(PostWriteReloadFailGuard)
    Corvid::ClaimSubmission.prepend(PostWriteReloadFailGuard)
  end

  TENANT_A = "tnt_claim_st_a"
  TENANT_B = "tnt_claim_st_b"
  TENANT_OTHER = "tnt_claim_st_other"
  FACILITY_A = "fac_claim_st_a"
  FACILITY_B = "fac_claim_st_b"
  POLL_AT = Time.zone.parse("2025-08-01 10:00:00 UTC")
  REMITTANCE_KEPT_MESSAGE = "Remittance kept; status poll disagreed"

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

  class CompositeAdapter
    def initialize(fail_identifier:, fail_with:, delegate:)
      @fail_identifier = fail_identifier
      @fail_with = fail_with
      @delegate = delegate
    end

    def check_status(claim_identifier)
      raise @fail_with if claim_identifier == @fail_identifier

      @delegate.check_status(claim_identifier)
    end
  end

  class PaidThenAcceptedAdapter < Corvid::Billing::MockClearinghouseAdapter
    def initialize(claim_id:, claim_identifier:)
      super()
      @claim_id = claim_id
      register_claim(claim_identifier, status: "accepted")
    end

    def check_status(claim_identifier)
      Corvid::ClaimSubmission.where(id: @claim_id).update_all(
        status: "paid",
        paid_amount_cents: 45_000
      )
      super
    end
  end

  class LoadErrorAdapter
    def check_status(_claim_identifier)
      raise LoadError, "synthetic load failure"
    end
  end

  class DeletingSecondClaimAdapter < Corvid::Billing::MockClearinghouseAdapter
    def initialize(delete_claim_id:, delete_on_identifier:)
      super()
      @delete_claim_id = delete_claim_id
      @delete_on_identifier = delete_on_identifier
    end

    def check_status(claim_identifier)
      if claim_identifier == @delete_on_identifier
        Corvid::ClaimSubmission.unscoped.where(id: @delete_claim_id).delete_all
      end
      super
    end
  end

  class TenantRehomingOnFirstPollAdapter < Corvid::Billing::MockClearinghouseAdapter
    def initialize(rehome_claim_id:, new_tenant:)
      super()
      @rehome_claim_id = rehome_claim_id
      @new_tenant = new_tenant
      @primed = false
    end

    def check_status(claim_identifier)
      unless @primed
        @primed = true
        Corvid::ClaimSubmission.unscoped.where(id: @rehome_claim_id).update_all(
          tenant_identifier: @new_tenant
        )
      end
      super(claim_identifier)
    end
  end

  class FacilityRehomingDuringCheckAdapter < Corvid::Billing::MockClearinghouseAdapter
    def initialize(rehome_claim_id:, new_facility:)
      super()
      @rehome_claim_id = rehome_claim_id
      @new_facility = new_facility
    end

    def check_status(claim_identifier)
      Corvid::ClaimSubmission.unscoped.where(id: @rehome_claim_id).update_all(
        facility_identifier: @new_facility
      )
      super(claim_identifier)
    end
  end

  class DeleteRowDuringCheckAdapter < Corvid::Billing::MockClearinghouseAdapter
    def initialize(delete_claim_id:)
      super()
      @delete_claim_id = delete_claim_id
    end

    def check_status(claim_identifier)
      Corvid::ClaimSubmission.unscoped.where(id: @delete_claim_id).delete_all
      super(claim_identifier)
    end
  end

  class IdentifierMutatingAdapter < Corvid::Billing::MockClearinghouseAdapter
    def initialize(claim_id:, claim_identifier:)
      super()
      @claim_id = claim_id
      register_claim(claim_identifier, status: "accepted")
    end

    def check_status(claim_identifier)
      Corvid::ClaimSubmission.where(id: @claim_id).update_all(claim_identifier: "CLM-MUTATED-ID")
      super(claim_identifier)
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

  # -- concurrent / stale in-memory claim (issue #387 gate) --------------------

  test "check skips when DB row was paid concurrently and adapter reports accepted" do
    @adapter.register_claim("CLM-RACE-ACC", status: "accepted")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-RACE-ACC", status: "submitted"
      )
      Corvid::ClaimSubmission.where(id: claim.id).update_all(
        status: "paid",
        paid_amount_cents: 45_000
      )
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :skipped, outcome.kind
      row = Corvid::ClaimSubmission.unscoped.find(claim.id)
      assert_equal "paid", row.status
      assert_equal 45_000, row.paid_amount_cents
      assert_nil billing_txn_for(claim, status: "completed")
    end
  end

  test "check skips when stale object shows submitted but DB row is paid and adapter reports denied" do
    @adapter.register_claim("CLM-RACE-DEN", status: "denied", reason: "syn_race_denied")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-RACE-DEN", status: "submitted"
      )
      Corvid::ClaimSubmission.where(id: claim.id).update_all(
        status: "paid",
        paid_amount_cents: 45_000
      )
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :skipped, outcome.kind
      row = Corvid::ClaimSubmission.unscoped.find(claim.id)
      assert_equal "paid", row.status
      assert_equal 45_000, row.paid_amount_cents
    end
  end

  test "check skips when DB row is paid concurrently and adapter reports different paid cents" do
    @adapter.register_claim("CLM-RACE-PAY", status: "paid", paid_amount_cents: 100)
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-RACE-PAY", status: "submitted"
      )
      Corvid::ClaimSubmission.where(id: claim.id).update_all(
        status: "paid",
        paid_amount_cents: 45_000
      )
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :skipped, outcome.kind
      row = Corvid::ClaimSubmission.unscoped.find(claim.id)
      assert_equal 45_000, row.paid_amount_cents
    end
  end

  test "pending poll does not persist unsaved in-memory money attributes on stale claim object" do
    @adapter.register_claim("CLM-RACE-ATTR", status: "pending")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-RACE-ATTR", status: "submitted",
        billed_amount_cents: 50_000
      )
      claim.billed_amount_cents = 1
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        service.check(claim)
      end

      row = Corvid::ClaimSubmission.unscoped.find(claim.id)
      assert_equal 50_000, row.billed_amount_cents
    end
  end

  test "check_all keeps paid row when adapter check_status concurrently marks it paid" do
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-RACE-ALL", status: "submitted",
        last_checked_at: nil
      )
      race_adapter = PaidThenAcceptedAdapter.new(claim_id: claim.id, claim_identifier: "CLM-RACE-ALL")
      service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: race_adapter)

      outcome = service.check_all(max_age: 1.hour).sole

      assert_equal :skipped, outcome.kind
      row = Corvid::ClaimSubmission.unscoped.find(claim.id)
      assert_equal "paid", row.status
      assert_equal 45_000, row.paid_amount_cents
      assert_nil billing_txn_for(claim, status: "completed")
    end
  end

  # -- ambient tenant on check_all -------------------------------------------

  test "check_all raises CrossTenantAccessError when ambient tenant conflicts without adapter call" do
    with_tenant(TENANT_A) do
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-AMB-ALL", status: "submitted",
        last_checked_at: nil
      )
    end
    @adapter.register_claim("CLM-AMB-ALL", status: "accepted")
    Corvid::TenantContext.current_tenant_identifier = TENANT_OTHER
    service = service_for(TENANT_A)

    assert_raises(Corvid::CrossTenantAccessError) { service.check_all(max_age: 1.hour) }
    assert_empty @adapter.check_calls
  ensure
    Corvid::TenantContext.reset!
  end

  # -- write-path exceptions ---------------------------------------------------

  test "check returns needs_review when poll write raises and in-memory status matches DB" do
    @adapter.register_claim("CLM-WRT-ONE", status: "paid", paid_amount_cents: 2**63)
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-WRT-ONE", status: "accepted"
      )
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :needs_review, outcome.kind
      db_status = Corvid::ClaimSubmission.unscoped.find(claim.id).status
      assert_equal db_status, claim.status
      refute_nil billing_txn_for(claim, status: "failed")
    end
  end

  test "check returns needs_review when record_status_poll! raises after valid paid amount passes billed gate" do
    @adapter.register_claim("CLM-WRT-DB-ONE", status: "paid", paid_amount_cents: 12_000)
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-WRT-DB-ONE", status: "accepted"
      )
      prior_status = claim.status
      prior_paid = claim.paid_amount_cents
      prior_checked = claim.last_checked_at
      service = service_for(TENANT_A)

      outcome = with_failing_record_status_poll! do
        service.check(claim)
      end

      assert_equal :needs_review, outcome.kind
      claim.reload
      assert_equal prior_status, claim.status
      assert_same_value prior_paid, claim.paid_amount_cents
      assert_same_value prior_checked, claim.last_checked_at
      refute_nil billing_txn_for(claim, status: "failed")
      assert_nil billing_txn_for(claim, status: "completed")
    end
  end

  test "check_all returns all outcomes when second claim record_status_poll! raises with valid paid amount" do
    @adapter.register_claim("CLM-WRT-DB-B1", status: "accepted")
    @adapter.register_claim("CLM-WRT-DB-B2", status: "paid", paid_amount_cents: 12_000)
    @adapter.register_claim("CLM-WRT-DB-B3", status: "accepted")
    with_tenant(TENANT_A) do
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-WRT-DB-B1", status: "submitted",
        last_checked_at: nil
      )
      failing = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-WRT-DB-B2", status: "accepted",
        last_checked_at: nil
      )
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-WRT-DB-B3", status: "submitted",
        last_checked_at: nil
      )
      prior_status = failing.status
      prior_paid = failing.paid_amount_cents
      service = service_for(TENANT_A)

      outcomes = with_failing_record_status_poll!(fail_reference: "CLM-WRT-DB-B2") do
        service.check_all(max_age: 1.hour)
      end

      assert_equal 3, outcomes.size
      by_id = outcomes.index_by { |o| o.claim.claim_identifier }
      assert_equal :updated, by_id["CLM-WRT-DB-B1"].kind
      assert_equal :needs_review, by_id["CLM-WRT-DB-B2"].kind
      assert_equal :updated, by_id["CLM-WRT-DB-B3"].kind
      failing.reload
      assert_equal prior_status, failing.status
      assert_same_value prior_paid, failing.paid_amount_cents
      refute_nil billing_txn_for(failing, status: "failed")
    end
  end

  test "check issues service and model row locks on paid report" do
    @adapter.register_claim(
      "CLM-PIN-LOCK-PAID",
      status: "paid",
      paid_amount_cents: 12_000,
      paid_date: Date.new(2025, 7, 11)
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PIN-LOCK-PAID", status: "accepted"
      )
      service = service_for(TENANT_A)

      sql = capture_sql { service.check(claim) }

      for_update_on_claims = sql.select do |statement|
        statement.match?(/FOR\s+UPDATE/i) && statement.match?(/corvid_claim_submissions/i)
      end
      assert_operator for_update_on_claims.size, :>=, 2,
        "expected at least two FOR UPDATE selects on corvid_claim_submissions, got: #{for_update_on_claims.join('; ')}"
    end
  end

  test "paid poll filling omitted remittance fields on partial paid remittance is remittance_kept" do
    stored_paid_on = Date.new(2025, 7, 20)
    @adapter.register_claim(
      "CLM-PART-REM-1",
      status: "paid",
      paid_amount_cents: 3_000,
      adjustment_amount_cents: 700,
      paid_date: stored_paid_on
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PART-REM-1", status: "accepted",
        billed_amount_cents: 10_000
      )
      claim.update_columns(paid_amount_cents: 3_000)
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :remittance_kept, outcome.kind
        assert_equal REMITTANCE_KEPT_MESSAGE, outcome.error
        claim.reload
        assert_equal "accepted", claim.status
        assert_equal 3_000, claim.paid_amount_cents
        assert_nil claim.adjustment_amount_cents
        assert_nil claim.paid_date
        assert_equal POLL_AT, claim.last_checked_at
        txn = billing_txn_for(claim, status: "completed")
        assert_equal REMITTANCE_KEPT_MESSAGE, txn.error_message
        assert_nil billing_txn_for(claim, status: "failed")
      end
    end
  end

  test "paid poll reporting paid cents when only adjustment remittance is stored is remittance_kept" do
    @adapter.register_claim(
      "CLM-PART-REM-2",
      status: "paid",
      paid_amount_cents: 3_000,
      adjustment_amount_cents: 500
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PART-REM-2", status: "accepted"
      )
      claim.update_columns(adjustment_amount_cents: 500)
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :remittance_kept, outcome.kind
        claim.reload
        assert_equal "accepted", claim.status
        assert_nil claim.paid_amount_cents
        assert_equal 500, claim.adjustment_amount_cents
        assert_equal POLL_AT, claim.last_checked_at
        assert_nil billing_txn_for(claim, status: "failed")
      end
    end
  end

  test "check_all returns all outcomes when second claim write raises" do
    @adapter.register_claim("CLM-WRT-B1", status: "accepted")
    @adapter.register_claim("CLM-WRT-B2", status: "paid", paid_amount_cents: 2**63)
    @adapter.register_claim("CLM-WRT-B3", status: "accepted")
    with_tenant(TENANT_A) do
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-WRT-B1", status: "submitted",
        last_checked_at: nil
      )
      failing = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-WRT-B2", status: "accepted",
        last_checked_at: nil
      )
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-WRT-B3", status: "submitted",
        last_checked_at: nil
      )
      prior_status = failing.status
      prior_paid = failing.paid_amount_cents
      service = service_for(TENANT_A)

      outcomes = service.check_all(max_age: 1.hour)

      assert_equal 3, outcomes.size
      by_id = outcomes.index_by { |o| o.claim.claim_identifier }
      assert_equal :updated, by_id["CLM-WRT-B1"].kind
      assert_includes %i[needs_review retry], by_id["CLM-WRT-B2"].kind
      assert_equal :updated, by_id["CLM-WRT-B3"].kind
      failing.reload
      assert_equal prior_status, failing.status
      assert_same_value prior_paid, failing.paid_amount_cents
      refute_nil billing_txn_for(failing, status: "failed")
    end
  end

  # -- non-StandardError adapter failures --------------------------------------

  test "check returns needs_review when base clearinghouse adapter raises NotImplementedError" do
    adapter = Corvid::Billing::ClearinghouseAdapter.new
    with_tenant(TENANT_A) do
      claim = build_claim(tenant: TENANT_A, facility: FACILITY_A, claim_identifier: "CLM-NIE-001")
      service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: adapter)

      outcome = service.check(claim)

      assert_equal :needs_review, outcome.kind
      assert_equal "submitted", claim.reload.status
      refute_nil billing_txn_for(claim, status: "failed")
    end
  end

  test "check_all continues after NotImplementedError from base clearinghouse adapter" do
    bad_id = "CLM-NIE-002"
    good_id = "CLM-NIE-003"
    with_tenant(TENANT_A) do
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: bad_id, status: "submitted",
        last_checked_at: nil
      )
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: good_id, status: "submitted",
        last_checked_at: nil
      )
      good_adapter = RecordingAdapter.new
      good_adapter.register_claim(good_id, status: "accepted")
      composite = CompositeAdapter.new(
        fail_identifier: bad_id,
        fail_with: NotImplementedError,
        delegate: good_adapter
      )
      service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: composite)

      outcomes = service.check_all(max_age: 1.hour)

      assert_equal 2, outcomes.size
      by_id = outcomes.index_by { |o| o.claim.claim_identifier }
      assert_equal :needs_review, by_id[bad_id].kind
      assert_equal :updated, by_id[good_id].kind
    end
  end

  # -- zero paid amount --------------------------------------------------------

  test "found paid with zero paid_amount_cents is needs_review and leaves row unchanged" do
    @adapter.register_claim("CLM-ZERO-PAY", status: "paid", paid_amount_cents: 0)
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-ZERO-PAY", status: "accepted"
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

  # -- stale stored adjustment -------------------------------------------------

  test "paid report without adjustment is remittance_kept when row already has adjustment cents" do
    @adapter.register_claim("CLM-STALE-ADJ", status: "paid", paid_amount_cents: 12_000)
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-STALE-ADJ", status: "accepted"
      )
      prior_checked = 1.day.ago
      claim.update_columns(
        adjustment_amount_cents: 4_000,
        last_checked_at: prior_checked,
        status: "accepted"
      )
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :remittance_kept, outcome.kind
        assert_equal REMITTANCE_KEPT_MESSAGE, outcome.error
        claim.reload
        assert_equal "accepted", claim.status
        assert_equal 4_000, claim.adjustment_amount_cents
        assert_equal POLL_AT, claim.last_checked_at
        txn = billing_txn_for(claim, status: "completed")
        refute_nil txn
        assert_equal REMITTANCE_KEPT_MESSAGE, txn.error_message
        assert_nil billing_txn_for(claim, status: "failed")
      end
    end
  end

  # -- check_all --------------------------------------------------------------

  # -- amendment 5: failed audit must not abort batch (A) --------------------

  test "check_all returns three outcomes when failed claim_status audit insert raises for one claim" do
    fail_reference = "CLM-AUD-BATCH-2"
    @adapter.register_claim("CLM-AUD-BATCH-1", status: "accepted")
    @adapter.register_claim("CLM-AUD-BATCH-3", status: "accepted")
    with_tenant(TENANT_A) do
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-AUD-BATCH-1", status: "submitted",
        last_checked_at: nil
      )
      middle = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: fail_reference, status: "submitted",
        last_checked_at: nil
      )
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-AUD-BATCH-3", status: "submitted",
        last_checked_at: nil
      )
      prior_checked = 4.hours.ago
      middle.update_columns(last_checked_at: prior_checked)
      service = service_for(TENANT_A)

      outcomes = with_failing_failed_audit_log(fail_reference:) do
        service.check_all(max_age: 1.hour)
      end

      assert_equal 3, outcomes.size
      by_id = outcomes.index_by { |o| o.claim.claim_identifier }
      assert_equal :updated, by_id["CLM-AUD-BATCH-1"].kind
      assert_equal :not_found, by_id[fail_reference].kind
      assert_equal :updated, by_id["CLM-AUD-BATCH-3"].kind
      middle.reload
      assert_equal prior_checked.to_i, middle.last_checked_at.to_i
      assert_equal "submitted", middle.status
    end
  end

  test "check on retry path returns outcome when failed claim_status audit insert raises" do
    retry_id = "CLM-AUD-RETRY-1"
    @adapter.fail_with(retry_id, Timeout::Error.new("synthetic timeout"))
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: retry_id, status: "submitted"
      )
      prior_status = claim.status
      service = service_for(TENANT_A)

      outcome = with_failing_failed_audit_log(fail_reference: retry_id) do
        service.check(claim)
      end

      assert_equal :retry, outcome.kind
      claim.reload
      assert_equal prior_status, claim.status
    end
  end

  # -- amendment 5: claim vanishes or moves during batch (B) -------------------

  test "check_all skips when adapter deletes claim row during poll" do
  delete_id = "CLM-VANISH-2"
  adapter = DeletingSecondClaimAdapter.new(delete_claim_id: nil, delete_on_identifier: delete_id)
  adapter.register_claim("CLM-VANISH-1", status: "accepted")
  adapter.register_claim(delete_id, status: "accepted")
  adapter.register_claim("CLM-VANISH-3", status: "accepted")
  with_tenant(TENANT_A) do
    build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-VANISH-1", status: "submitted",
      last_checked_at: nil
    )
    doomed = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: delete_id, status: "submitted",
      last_checked_at: nil
    )
    adapter.instance_variable_set(:@delete_claim_id, doomed.id)
    build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-VANISH-3", status: "submitted",
      last_checked_at: nil
    )
    service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: adapter)

    outcomes = service.check_all(max_age: 1.hour)

    assert_equal 3, outcomes.size
    by_id = outcomes.index_by { |o| o.claim.claim_identifier }
    assert_equal :updated, by_id["CLM-VANISH-1"].kind
    assert_equal :skipped, by_id[delete_id].kind
    assert_equal :updated, by_id["CLM-VANISH-3"].kind
    assert_equal 0, Corvid::ClaimSubmission.unscoped.where(id: doomed.id).count
    assert_nil billing_txn_for(doomed, status: "failed")
    assert_nil billing_txn_for(doomed, status: "completed")
  end
  end

  test "check_all skips rehomed claim without adapter call and continues batch" do
  rehomed_id = "CLM-REHOME-2"
  adapter = TenantRehomingOnFirstPollAdapter.new(
    rehome_claim_id: nil,
    new_tenant: TENANT_OTHER
  )
  adapter.register_claim("CLM-REHOME-1", status: "accepted")
  adapter.register_claim(rehomed_id, status: "accepted")
  adapter.register_claim("CLM-REHOME-3", status: "accepted")
  with_tenant(TENANT_A) do
    build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-REHOME-1", status: "submitted",
      last_checked_at: nil
    )
    rehomed = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: rehomed_id, status: "submitted",
      last_checked_at: nil
    )
    adapter.instance_variable_set(:@rehome_claim_id, rehomed.id)
    build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-REHOME-3", status: "submitted",
      last_checked_at: nil
    )
    service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: adapter)

    outcomes = service.check_all(max_age: 1.hour)

    refute_includes adapter.checked, rehomed_id
    by_id = outcomes.index_by { |o| o.claim.claim_identifier }
    assert_equal :updated, by_id["CLM-REHOME-1"].kind
    assert_equal :skipped, by_id[rehomed_id].kind
    assert_equal :updated, by_id["CLM-REHOME-3"].kind
  end
  end

  # -- amendment 5: ScriptError from adapter (C) -----------------------------

  test "check returns needs_review when adapter raises LoadError and logs failed audit" do
  with_tenant(TENANT_A) do
    claim = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-LOAD-ERR-1", status: "submitted"
    )
    prior_checked = 1.day.ago
    claim.update_columns(last_checked_at: prior_checked)
    service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: LoadErrorAdapter.new)

    outcome = service.check(claim)

    assert_equal :needs_review, outcome.kind
    claim.reload
    assert_equal prior_checked.to_i, claim.last_checked_at.to_i
    assert_equal "submitted", claim.status
    refute_nil billing_txn_for(claim, status: "failed")
  end
  end

  test "check_all continues after adapter LoadError" do
  adapter = CompositeAdapter.new(
    fail_identifier: "CLM-LOAD-BAD",
    fail_with: LoadError,
    delegate: RecordingAdapter.new
  )
  delegate = adapter.instance_variable_get(:@delegate)
  delegate.register_claim("CLM-LOAD-GOOD", status: "accepted")
  with_tenant(TENANT_A) do
    build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-LOAD-BAD", status: "submitted",
      last_checked_at: nil
    )
    build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-LOAD-GOOD", status: "submitted",
      last_checked_at: nil
    )
    service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: adapter)

    outcomes = service.check_all(max_age: 1.hour)

    by_id = outcomes.index_by { |o| o.claim.claim_identifier }
    assert_equal :needs_review, by_id["CLM-LOAD-BAD"].kind
    assert_equal :updated, by_id["CLM-LOAD-GOOD"].kind
  end
  end

  # -- amendment 5: audit identifiers from database (D) ----------------------

  test "not_found failed audit uses persisted patient_identifier not dirty in-memory value" do
  with_tenant(TENANT_A) do
    claim = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-AUD-PT-1", status: "submitted",
      patient_identifier: "pt_persisted_poll"
    )
    claim.patient_identifier = "pt_dirty"
    service = service_for(TENANT_A)

    service.check(claim)

    txn = Corvid::BillingTransaction.unscoped.find_by(
      tenant_identifier: TENANT_A,
      transaction_type: "claim_status",
      reference_identifier: "CLM-AUD-PT-1",
      status: "failed"
    )
    refute_nil txn
    assert_equal "pt_persisted_poll", txn.patient_identifier
  end
  end

  # -- amendment 5: omitted paid_date over stored (E) --------------------------

  test "paid report omitting paid_date is remittance_kept when row stores paid_date" do
  stored_paid_on = Date.new(2025, 6, 10)
  @adapter.register_claim(
    "CLM-OMIT-PDATE",
    status: "paid",
    paid_amount_cents: 15_000,
    paid_date: nil
  )
  with_tenant(TENANT_A) do
    claim = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-OMIT-PDATE", status: "accepted"
    )
    prior_checked = 2.days.ago
    claim.update_columns(paid_date: stored_paid_on, last_checked_at: prior_checked)
    service = service_for(TENANT_A)

    travel_to POLL_AT do
      outcome = service.check(claim)

      assert_equal :remittance_kept, outcome.kind
      assert_equal REMITTANCE_KEPT_MESSAGE, outcome.error
      claim.reload
      assert_equal "accepted", claim.status
      assert_equal stored_paid_on, claim.paid_date
      assert_equal POLL_AT, claim.last_checked_at
      txn = billing_txn_for(claim, status: "completed")
      refute_nil txn
      assert_equal REMITTANCE_KEPT_MESSAGE, txn.error_message
      assert_nil billing_txn_for(claim, status: "failed")
    end
  end
  end

  # -- amendment 5: pins (G) — expected passing today --------------------------

  test "determined check issues row lock SQL on corvid_claim_submissions" do
  @adapter.register_claim("CLM-PIN-LOCK", status: "accepted")
  with_tenant(TENANT_A) do
    claim = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-PIN-LOCK", status: "submitted"
    )
    service = service_for(TENANT_A)

    sql = capture_sql { service.check(claim) }

    locked = sql.grep(/FOR\s+UPDATE/i)
    refute_empty locked
    assert locked.any? { |statement| statement.match?(/corvid_claim_submissions/i) },
           "expected FOR UPDATE on corvid_claim_submissions, got: #{locked.join('; ')}"
  end
  end

  test "completed audit insert failure yields needs_review without completed txn or row change" do
  @adapter.register_claim("CLM-PIN-COMP-AUD", status: "accepted")
  with_tenant(TENANT_A) do
    claim = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-PIN-COMP-AUD", status: "submitted"
    )
    prior_checked = claim.last_checked_at
    prior_status = claim.status
    service = service_for(TENANT_A)

    outcome = with_failing_completed_audit_log(claim_identifier: "CLM-PIN-COMP-AUD") do
      travel_to(POLL_AT) { service.check(claim) }
    end

    assert_equal :needs_review, outcome.kind
    claim.reload
    assert_equal prior_status, claim.status
    assert_same_value prior_checked, claim.last_checked_at
    assert_nil billing_txn_for(claim, status: "completed")
    refute_nil billing_txn_for(claim, status: "failed")
  end
  end

  test "check skips when adapter mutates claim_identifier during poll" do
  with_tenant(TENANT_A) do
    claim = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-PIN-ID-MUT", status: "submitted"
    )
    adapter = IdentifierMutatingAdapter.new(claim_id: claim.id, claim_identifier: "CLM-PIN-ID-MUT")
    service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: adapter)

    outcome = service.check(claim)

    assert_equal :skipped, outcome.kind
    row = Corvid::ClaimSubmission.unscoped.find(claim.id)
    assert_equal "CLM-MUTATED-ID", row.claim_identifier
    assert_equal "submitted", row.status
    assert_nil billing_txn_for(claim, status: "completed")
  end
  end

  test "caller claim object reflects DB after determined check without test reload" do
  @adapter.register_claim("CLM-PIN-SYNC-OK", status: "accepted")
  with_tenant(TENANT_A) do
    claim = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-PIN-SYNC-OK", status: "submitted"
    )
    service = service_for(TENANT_A)

    travel_to POLL_AT do
      service.check(claim)
      assert_equal "accepted", claim.status
      assert_equal POLL_AT, claim.last_checked_at
    end
  end
  end

  test "caller claim status matches DB after write failure without test reload" do
  @adapter.register_claim("CLM-PIN-SYNC-FAIL", status: "paid", paid_amount_cents: 2**63)
  with_tenant(TENANT_A) do
    claim = build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-PIN-SYNC-FAIL", status: "accepted"
    )
    service = service_for(TENANT_A)

    service.check(claim)
    db_status = Corvid::ClaimSubmission.unscoped.find(claim.id).status
    assert_equal db_status, claim.status
  end
  end

  test "facility scoped check_all polls only that facility" do
  facility_adapter = RecordingAdapter.new
  facility_adapter.register_claim("CLM-PIN-FAC-A", status: "accepted")
  facility_adapter.register_claim("CLM-PIN-FAC-B", status: "accepted")
  with_tenant(TENANT_A) do
    build_claim(
      tenant: TENANT_A, facility: FACILITY_A,
      claim_identifier: "CLM-PIN-FAC-A", status: "submitted",
      last_checked_at: nil
    )
    other_facility = build_claim(
      tenant: TENANT_A, facility: FACILITY_B,
      claim_identifier: "CLM-PIN-FAC-B", status: "submitted",
      last_checked_at: nil
    )
    service = Corvid::ClaimStatusService.new(
      tenant: TENANT_A, facility: FACILITY_A, adapter: facility_adapter
    )

    outcomes = service.check_all(max_age: 1.hour)

    assert_equal 1, outcomes.size
    assert_equal :updated, outcomes.sole.kind
    assert_equal [ "CLM-PIN-FAC-A" ], facility_adapter.checked
    assert_nil other_facility.reload.last_checked_at
    assert_equal "submitted", other_facility.status
  end
  end

  # -- amendment 6: paid values already stored (gate round 3) ---------------

  test "paid report conflicting with stored payment fields is remittance_kept without overwriting remittance" do
    stored_paid_on = Date.new(2025, 7, 1)
    @adapter.register_claim(
      "CLM-PAID-CONFLICT-1",
      status: "paid",
      paid_amount_cents: 1,
      adjustment_amount_cents: 0,
      paid_date: Date.new(2030, 1, 1)
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PAID-CONFLICT-1", status: "accepted"
      )
      prior_checked = 1.day.ago
      claim.update_columns(
        paid_amount_cents: 8_000,
        adjustment_amount_cents: 2_000,
        paid_date: stored_paid_on,
        last_checked_at: prior_checked
      )
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :remittance_kept, outcome.kind
        assert_equal REMITTANCE_KEPT_MESSAGE, outcome.error
        claim.reload
        assert_equal "accepted", claim.status
        assert_equal 8_000, claim.paid_amount_cents
        assert_equal 2_000, claim.adjustment_amount_cents
        assert_equal stored_paid_on, claim.paid_date
        assert_equal POLL_AT, claim.last_checked_at
        txn = billing_txn_for(claim, status: "completed")
        refute_nil txn
        assert_equal REMITTANCE_KEPT_MESSAGE, txn.error_message
        assert_nil billing_txn_for(claim, status: "failed")
      end
    end
  end

  test "paid report explicit zero adjustment over stored adjustment is remittance_kept without overwriting remittance" do
    stored_paid_on = Date.new(2025, 7, 1)
    @adapter.register_claim(
      "CLM-PAID-CONFLICT-ADJ",
      status: "paid",
      paid_amount_cents: 12_000,
      adjustment_amount_cents: 0,
      paid_date: stored_paid_on
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PAID-CONFLICT-ADJ", status: "accepted"
      )
      prior_checked = 2.days.ago
      claim.update_columns(
        adjustment_amount_cents: 4_000,
        last_checked_at: prior_checked
      )
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :remittance_kept, outcome.kind
        assert_equal REMITTANCE_KEPT_MESSAGE, outcome.error
        claim.reload
        assert_equal "accepted", claim.status
        assert_equal 4_000, claim.adjustment_amount_cents
        assert_equal POLL_AT, claim.last_checked_at
        txn = billing_txn_for(claim, status: "completed")
        refute_nil txn
        assert_equal REMITTANCE_KEPT_MESSAGE, txn.error_message
        assert_nil billing_txn_for(claim, status: "failed")
      end
    end
  end

  test "PIN paid report matching stored payment fields updates to paid" do
    stored_paid_on = Date.new(2025, 7, 1)
    @adapter.register_claim(
      "CLM-PAID-AGREE-1",
      status: "paid",
      paid_amount_cents: 8_000,
      adjustment_amount_cents: 2_000,
      paid_date: stored_paid_on
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PAID-AGREE-1", status: "accepted"
      )
      claim.update_columns(
        paid_amount_cents: 8_000,
        adjustment_amount_cents: 2_000,
        paid_date: stored_paid_on
      )
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :updated, outcome.kind
      claim.reload
      assert_equal "paid", claim.status
      assert_equal 8_000, claim.paid_amount_cents
      assert_equal 2_000, claim.adjustment_amount_cents
      assert_equal stored_paid_on, claim.paid_date
    end
  end

  # -- payment policy: remittance wins over status poll (Rule 1) --------------

  test "accepted report with stored remittance is remittance_kept and advances last_checked_at" do
    stored_paid_on = Date.new(2025, 7, 5)
    @adapter.register_claim("CLM-REM-ACC", status: "accepted")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-REM-ACC", status: "submitted"
      )
      claim.update_columns(paid_amount_cents: 9_000, paid_date: stored_paid_on)
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :remittance_kept, outcome.kind
        assert_equal REMITTANCE_KEPT_MESSAGE, outcome.error
        claim.reload
        assert_equal "submitted", claim.status
        assert_equal 9_000, claim.paid_amount_cents
        assert_equal stored_paid_on, claim.paid_date
        assert_equal POLL_AT, claim.last_checked_at
        txn = billing_txn_for(claim, status: "completed")
        assert_equal REMITTANCE_KEPT_MESSAGE, txn.error_message
        assert_nil billing_txn_for(claim, status: "failed")
      end
    end
  end

  test "rejected report with stored remittance is remittance_kept without status change" do
    @adapter.register_claim("CLM-REM-REJ", status: "rejected", reason: "syn_rem_rej")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-REM-REJ", status: "accepted"
      )
      claim.update_columns(paid_amount_cents: 7_500)
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :remittance_kept, outcome.kind
        assert_equal REMITTANCE_KEPT_MESSAGE, outcome.error
        claim.reload
        assert_equal "accepted", claim.status
        assert_equal 7_500, claim.paid_amount_cents
        assert_equal POLL_AT, claim.last_checked_at
        assert_equal REMITTANCE_KEPT_MESSAGE, billing_txn_for(claim, status: "completed").error_message
        assert_nil billing_txn_for(claim, status: "failed")
      end
    end
  end

  test "denied report with stored remittance is remittance_kept without status change" do
    @adapter.register_claim("CLM-REM-DEN", status: "denied", reason: "syn_rem_den")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-REM-DEN", status: "accepted"
      )
      claim.update_columns(adjustment_amount_cents: 1_200)
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :remittance_kept, outcome.kind
        assert_equal REMITTANCE_KEPT_MESSAGE, outcome.error
        claim.reload
        assert_equal "accepted", claim.status
        assert_equal 1_200, claim.adjustment_amount_cents
        assert_equal POLL_AT, claim.last_checked_at
        assert_nil billing_txn_for(claim, status: "failed")
      end
    end
  end

  test "pending poll with stored remittance leaves payment fields unchanged" do
    stored_paid_on = Date.new(2025, 6, 20)
    @adapter.register_claim("CLM-REM-PND", status: "pending")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-REM-PND", status: "accepted"
      )
      claim.update_columns(paid_amount_cents: 6_000, paid_date: stored_paid_on)
      service = service_for(TENANT_A)

      travel_to POLL_AT do
        outcome = service.check(claim)

        assert_equal :unchanged, outcome.kind
        claim.reload
        assert_equal "accepted", claim.status
        assert_equal 6_000, claim.paid_amount_cents
        assert_equal stored_paid_on, claim.paid_date
        assert_equal POLL_AT, claim.last_checked_at
        refute_nil billing_txn_for(claim, status: "completed")
      end
    end
  end

  # -- payment policy: paid amount vs billed (Rule 2) -------------------------

  test "paid report above billed amount is needs_review without changing row or last_checked_at" do
    @adapter.register_claim(
      "CLM-R2-OVER",
      status: "paid",
      paid_amount_cents: 55_000,
      paid_date: Date.new(2025, 7, 12)
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-R2-OVER", status: "accepted",
        billed_amount_cents: 50_000
      )
      prior_checked = 1.day.ago
      claim.update_columns(last_checked_at: prior_checked)
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :needs_review, outcome.kind
      assert_equal "Paid amount exceeds billed amount", outcome.error
      claim.reload
      assert_equal "accepted", claim.status
      assert_nil claim.paid_amount_cents
      assert_equal prior_checked.to_i, claim.last_checked_at.to_i
      refute_nil billing_txn_for(claim, status: "failed")
      assert_nil billing_txn_for(claim, status: "completed")
    end
  end

  test "paid report equal to billed amount records paid normally" do
    paid_on = Date.new(2025, 7, 18)
    @adapter.register_claim(
      "CLM-R2-EQ",
      status: "paid",
      paid_amount_cents: 50_000,
      paid_date: paid_on
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-R2-EQ", status: "accepted",
        billed_amount_cents: 50_000
      )
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :updated, outcome.kind
      claim.reload
      assert_equal "paid", claim.status
      assert_equal 50_000, claim.paid_amount_cents
      assert_equal paid_on, claim.paid_date
      refute_nil billing_txn_for(claim, status: "completed")
    end
  end

  test "paid report on row with nil billed_amount_cents is needs_review with Billed amount missing" do
    @adapter.register_claim(
      "CLM-R2-NIL-BILLED",
      status: "paid",
      paid_amount_cents: 10_000
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-R2-NIL-BILLED", status: "accepted"
      )
      prior_checked = 3.hours.ago
      claim.update_columns(billed_amount_cents: nil, last_checked_at: prior_checked)
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :needs_review, outcome.kind
      assert_equal "Billed amount missing", outcome.error
      claim.reload
      assert_equal "accepted", claim.status
      assert_nil claim.paid_amount_cents
      assert_equal prior_checked.to_i, claim.last_checked_at.to_i
      refute_nil billing_txn_for(claim, status: "failed")
      assert_nil billing_txn_for(claim, status: "completed")
    end
  end

  test "paid above billed is needs_review before remittance_kept when remittance is stored" do
    @adapter.register_claim(
      "CLM-R2-BEFORE-R1",
      status: "paid",
      paid_amount_cents: 55_000,
      paid_date: Date.new(2025, 7, 20)
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-R2-BEFORE-R1", status: "accepted",
        billed_amount_cents: 50_000
      )
      prior_checked = 2.days.ago
      claim.update_columns(paid_amount_cents: 8_000, last_checked_at: prior_checked)
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :needs_review, outcome.kind
      assert_equal "Paid amount exceeds billed amount", outcome.error
      claim.reload
      assert_equal "accepted", claim.status
      assert_equal 8_000, claim.paid_amount_cents
      assert_equal prior_checked.to_i, claim.last_checked_at.to_i
      refute_nil billing_txn_for(claim, status: "failed")
      assert_nil billing_txn_for(claim, status: "completed")
    end
  end

  test "PIN paid report with empty stored payment fields updates row as today" do
    paid_on = Date.new(2025, 8, 10)
    @adapter.register_claim(
      "CLM-PAID-FRESH-1",
      status: "paid",
      paid_amount_cents: 11_000,
      adjustment_amount_cents: 1_500,
      paid_date: paid_on
    )
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PAID-FRESH-1", status: "accepted"
      )
      service = service_for(TENANT_A)

      outcome = service.check(claim)

      assert_equal :updated, outcome.kind
      claim.reload
      assert_equal "paid", claim.status
      assert_equal 11_000, claim.paid_amount_cents
      assert_equal 1_500, claim.adjustment_amount_cents
      assert_equal paid_on, claim.paid_date
    end
  end

  # -- amendment 6: undetermined outcome not relabelled skipped --------------

  test "check not_found stays not_found when adapter rehomes facility during poll and logs failed audit" do
    poll_id = "CLM-UNDET-NF-REHOME"
    adapter = FacilityRehomingDuringCheckAdapter.new(rehome_claim_id: nil, new_facility: FACILITY_B)
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: poll_id, status: "submitted"
      )
      adapter.instance_variable_set(:@rehome_claim_id, claim.id)
      service = Corvid::ClaimStatusService.new(
        tenant: TENANT_A, facility: FACILITY_A, adapter: adapter
      )

      outcome = service.check(claim)

      refute_equal :skipped, outcome.kind
      assert_equal :not_found, outcome.kind
      txn = Corvid::BillingTransaction.unscoped.find_by(
        tenant_identifier: TENANT_A,
        transaction_type: "claim_status",
        reference_identifier: poll_id,
        status: "failed"
      )
      refute_nil txn
    end
  end

  test "check zero paid stays needs_review when adapter deletes row during poll and logs failed audit" do
    poll_id = "CLM-UNDET-ZERO-DEL"
    adapter = DeleteRowDuringCheckAdapter.new(delete_claim_id: nil)
    adapter.register_claim(poll_id, status: "paid", paid_amount_cents: 0)
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: poll_id, status: "accepted"
      )
      adapter.instance_variable_set(:@delete_claim_id, claim.id)
      service = Corvid::ClaimStatusService.new(tenant: TENANT_A, adapter: adapter)

      outcome = service.check(claim)

      refute_equal :skipped, outcome.kind
      assert_equal :needs_review, outcome.kind
      txn = Corvid::BillingTransaction.unscoped.find_by(
        tenant_identifier: TENANT_A,
        transaction_type: "claim_status",
        reference_identifier: poll_id,
        status: "failed"
      )
      refute_nil txn
    end
  end

  # -- amendment 6: persisted poll identifier --------------------------------

  test "check uses persisted claim_identifier for adapter not dirty in-memory value" do
    @adapter.register_claim("CLM-PERSISTED-1", status: "accepted")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-PERSISTED-1", status: "submitted"
      )
      claim.claim_identifier = "CLM-DIRTY-1"
      service = service_for(TENANT_A)

      service.check(claim)

      assert_includes @adapter.check_calls, "CLM-PERSISTED-1"
      refute_includes @adapter.check_calls, "CLM-DIRTY-1"
    end
  end

  # -- amendment 6: no per-call service instance state -----------------------

  test "check leaves service instance variables unchanged after success and failure paths" do
    @adapter.register_claim("CLM-IVAR-OK", status: "accepted")
    with_tenant(TENANT_A) do
      ok = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-IVAR-OK", status: "submitted"
      )
      fail_claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-IVAR-NF", status: "submitted"
      )
      service = service_for(TENANT_A)
      before = service.instance_variables.sort

      service.check(ok)
      service.check(fail_claim)

      assert_equal before, service.instance_variables.sort
    end
  end

  # -- amendment 6: batch survives post-write reload failure ---------------

  test "check_all returns three outcomes when post-write reload fails on first claim only" do
    @adapter.register_claim("CLM-RELOAD-1", status: "accepted")
    @adapter.register_claim("CLM-RELOAD-2", status: "accepted")
    @adapter.register_claim("CLM-RELOAD-3", status: "accepted")
    with_tenant(TENANT_A) do
      first = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-RELOAD-1", status: "submitted",
        last_checked_at: nil
      )
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-RELOAD-2", status: "submitted",
        last_checked_at: nil
      )
      build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: "CLM-RELOAD-3", status: "submitted",
        last_checked_at: nil
      )
      service = service_for(TENANT_A)

      outcomes = with_post_write_reload_failure(claim_id: first.id) do
        service.check_all(max_age: 1.hour)
      end

      assert_equal 3, outcomes.size
      by_id = outcomes.index_by { |o| o.claim.claim_identifier }
      assert_equal :updated, by_id["CLM-RELOAD-1"].kind
      assert_equal :updated, by_id["CLM-RELOAD-2"].kind
      assert_equal :updated, by_id["CLM-RELOAD-3"].kind
      first.reload
      assert_equal "accepted", first.status
    end
  end

  test "PIN facility scoped check skips update when adapter moves row to another facility during poll" do
    poll_id = "CLM-SCOPE-REHOME"
    adapter = FacilityRehomingDuringCheckAdapter.new(rehome_claim_id: nil, new_facility: FACILITY_B)
    adapter.register_claim(poll_id, status: "accepted")
    with_tenant(TENANT_A) do
      claim = build_claim(
        tenant: TENANT_A, facility: FACILITY_A,
        claim_identifier: poll_id, status: "submitted"
      )
      adapter.instance_variable_set(:@rehome_claim_id, claim.id)
      prior_status = claim.status
      service = Corvid::ClaimStatusService.new(
        tenant: TENANT_A, facility: FACILITY_A, adapter: adapter
      )

      outcome = service.check(claim)

      refute_equal :updated, outcome.kind
      row = Corvid::ClaimSubmission.unscoped.find(claim.id)
      assert_equal prior_status, row.status
      assert_nil billing_txn_for(claim, status: "completed")
    end
  end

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

  def assert_same_value(expected, actual, msg = nil)
    expected.nil? ? assert_nil(actual, msg) : assert_equal(expected, actual, msg)
  end

  def capture_sql
    statements = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql]
      statements << sql if sql
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      yield
    end

    statements
  end

  def with_failing_failed_audit_log(fail_reference:)
    klass = Corvid::BillingTransaction.singleton_class
    original = klass.instance_method(:log_transaction!)
    klass.define_method(:log_transaction!) do |**kwargs|
      if kwargs[:status] == "failed" && kwargs[:reference] == fail_reference
        raise ActiveRecord::StatementInvalid, "PG::SyntheticFailure: synthetic failed audit insert"
      end

      original.bind_call(self, **kwargs)
    end
    yield
  ensure
    klass.define_method(:log_transaction!, original)
  end

  def with_post_write_reload_failure(claim_id:)
    Thread.current[:corvid_claim_reload_fail_id] = claim_id
    yield
  ensure
    Thread.current[:corvid_claim_reload_fail_id] = nil
  end

  def with_failing_record_status_poll!(fail_reference: nil)
    klass = Corvid::ClaimSubmission
    original = klass.instance_method(:record_status_poll!)
    klass.define_method(:record_status_poll!) do |attributes|
      ref = claim_identifier
      if fail_reference.nil? || ref == fail_reference
        raise ActiveRecord::StatementInvalid, "PG::SyntheticFailure: synthetic record_status_poll!"
      end

      original.bind_call(self, attributes)
    end
    yield
  ensure
    klass.define_method(:record_status_poll!, original)
  end

  def with_failing_completed_audit_log(claim_identifier:)
    klass = Corvid::BillingTransaction.singleton_class
    original = klass.instance_method(:log_transaction!)
    klass.define_method(:log_transaction!) do |**kwargs|
      if kwargs[:status] == "completed" && kwargs[:type] == "claim_status" &&
         kwargs[:reference] == claim_identifier
        raise ActiveRecord::StatementInvalid, "PG::SyntheticFailure: synthetic completed audit insert"
      end

      original.bind_call(self, **kwargs)
    end
    yield
  ensure
    klass.define_method(:log_transaction!, original)
  end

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
