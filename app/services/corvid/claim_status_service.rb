# frozen_string_literal: true

module Corvid
  # Polls claim status through a Billing::ClearinghouseAdapter.
  #
  # The claim's persisted tenant, and its facility when this service was
  # given one, are checked before the adapter is called. check_all refuses
  # a conflicting ambient tenant before it enters the service tenant. A
  # submitted or accepted claim with an identifier is eligible. That rule
  # is applied again after the adapter returns, on a row locked and loaded
  # fresh: the locked status must still be submitted or accepted, and the
  # locked identifier must be the one that was polled. Otherwise the poll
  # is skipped and nothing is written. Unsaved attributes on the caller's
  # object are never saved. After a determined write, and after a write
  # that rolls back, the caller's object is reloaded from the database.
  #
  # Accepted, rejected, and denied reports record that status. A pending
  # report records the poll time and leaves status as it is. Paid records
  # a paid_amount_cents greater than zero and, when the report includes
  # them, the adjustment and paid date. A paid report without that positive
  # amount, a paid report that omits an adjustment the locked row already
  # stores, anything that is not a ClaimStatusReport, and a not_found
  # report leave the claim row unchanged, including last_checked_at. An
  # unavailable report, and StandardError or Timeout::Error from the
  # adapter, do the same and are retry. NotImplementedError from the
  # adapter is needs_review. The stored error is a fixed message or the
  # exception class name, never the exception message.
  #
  # A determined poll (:updated or :unchanged) writes the locked claim and
  # a completed claim_status BillingTransaction in one transaction, through
  # ClaimSubmission#record_status_poll! so the PRC submission gate still
  # applies. An undetermined poll logs a failed claim_status transaction
  # and does not write the claim. A StandardError from that write, including
  # the completed audit insert, rolls the row back and becomes needs_review.
  # The failed audit is logged in a following step. A StandardError from
  # that log still returns the outcome. CrossTenantAccessError still raises.
  # Database work runs inside the service tenant.
  class ClaimStatusService
    include ExplicitTenantScope

    Outcome = Data.define(:kind, :claim, :error, :reason)
    PollDecision = Data.define(:kind, :attrs, :error, :reason)

    NOT_FOUND_MESSAGE = "Claim not found"
    UNAVAILABLE_MESSAGE = "Claim status unavailable"
    REVIEW_MESSAGE = "Claim status needs review"
    PAID_AMOUNT_MISSING = "Paid amount missing"
    NOT_IMPLEMENTED_MESSAGE = "Claim status is not implemented"
    ADAPTER_ERROR = "StandardError"
    NOT_IMPLEMENTED = :not_implemented
    DETERMINED = %i[updated unchanged].freeze

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil, adapter:)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      raise ArgumentError, "adapter is required" if adapter.nil?

      @adapter = adapter
    end

    def check(claim)
      guard_referral!(claim)
      return outcome(:skipped, claim) unless pollable?(claim)

      polled_identifier = claim.claim_identifier
      deliver(claim, read_adapter(polled_identifier), polled_identifier)
    end

    def check_all(max_age: 1.hour)
      guard_ambient_tenant!
      with_service_tenant { due_claims(max_age).map { |claim| check(claim) } }
    end

    private

    def deliver(claim, report, polled_identifier)
      return failure(claim, :needs_review, NOT_IMPLEMENTED_MESSAGE) if report == NOT_IMPLEMENTED
      return failure(claim, :retry, safe_error_name(report)) if report.is_a?(StandardError)

      apply_report(claim, report, polled_identifier)
    end

    def read_adapter(polled_identifier)
      @adapter.check_status(polled_identifier)
    rescue NotImplementedError
      NOT_IMPLEMENTED
    rescue StandardError => error
      error
    end

    def apply_report(claim, report, polled_identifier)
      return failure(claim, :needs_review, REVIEW_MESSAGE) unless report.is_a?(Billing::ClaimStatusReport)
      return failure(claim, :not_found, NOT_FOUND_MESSAGE) if report.not_found?
      return failure(claim, :retry, UNAVAILABLE_MESSAGE) if report.unavailable?
      return failure(claim, :needs_review, REVIEW_MESSAGE) unless report.found?

      commit_found(claim, report, polled_identifier)
    end

    def commit_found(claim, report, polled_identifier)
      decision = locked_write(claim, report, polled_identifier)
      return decision if decision.is_a?(Outcome)

      finish_write(claim, decision)
    end

    def locked_write(claim, report, polled_identifier)
      write_locked(claim, report, polled_identifier)
    rescue CrossTenantAccessError
      raise
    rescue StandardError
      finish_failed_write(claim)
    end

    def write_locked(claim, report, polled_identifier)
      decision = nil
      with_service_tenant do
        ClaimSubmission.transaction(requires_new: true) do
          # Fresh row. claim.lock! would keep the caller's unsaved attributes.
          locked = ClaimSubmission.lock.find(claim.id)
          decision = locked_decision(locked, report, polled_identifier)
          persist_locked!(locked, decision) if determined?(decision)
        end
      end
      decision
    end

    def locked_decision(locked, report, polled_identifier)
      return poll_decision(:skipped) unless pollable_locked?(locked, polled_identifier)

      decision_for(locked, report)
    end

    def pollable_locked?(locked, polled_identifier)
      polled_identifier.present? && locked.claim_identifier == polled_identifier && locked.pending?
    end

    def decision_for(locked, report)
      case report.status
      when "pending"
        pending_decision(locked, report)
      when "paid"
        paid_decision(locked, report)
      when "accepted", "rejected", "denied"
        status_decision(locked, report)
      else
        poll_decision(:needs_review, error: REVIEW_MESSAGE)
      end
    end

    def pending_decision(locked, report)
      attrs = { last_checked_at: Time.current }
      poll_decision(poll_kind(locked, attrs), attrs: attrs, reason: report.reason)
    end

    def status_decision(locked, report)
      attrs = { status: report.status, last_checked_at: Time.current }
      poll_decision(poll_kind(locked, attrs), attrs: attrs, reason: report.reason)
    end

    def paid_decision(locked, report)
      refusal = paid_refusal(locked, report)
      return refusal if refusal

      attrs = paid_attributes(report)
      poll_decision(poll_kind(locked, attrs), attrs: attrs, reason: report.reason)
    end

    def paid_refusal(locked, report)
      return poll_decision(:needs_review, error: PAID_AMOUNT_MISSING) unless positive_cents?(report.paid_amount_cents)
      return poll_decision(:needs_review, error: REVIEW_MESSAGE) if omitted_stored_adjustment?(locked, report)

      nil
    end

    def positive_cents?(value)
      value.is_a?(Integer) && value.positive?
    end

    def omitted_stored_adjustment?(locked, report)
      report.adjustment_amount_cents.nil? && !locked.adjustment_amount_cents.nil?
    end

    def paid_attributes(report)
      attrs = {
        status: "paid",
        paid_amount_cents: report.paid_amount_cents,
        last_checked_at: Time.current
      }
      copy_present(attrs, :adjustment_amount_cents, report.adjustment_amount_cents)
      copy_present(attrs, :paid_date, report.paid_date)
      attrs
    end

    def copy_present(attrs, key, value)
      attrs[key] = value unless value.nil?
    end

    def persist_locked!(locked, decision)
      locked.record_status_poll!(decision.attrs)
      log_claim_status!(locked, status: "completed")
    end

    def determined?(decision)
      DETERMINED.include?(decision.kind)
    end

    def finish_write(claim, decision)
      sync_claim!(claim)
      return failure(claim, decision.kind, decision.error) if decision.error

      outcome(decision.kind, claim, reason: decision.reason)
    end

    def finish_failed_write(claim)
      sync_claim!(claim)
      log_failed_quietly(claim, REVIEW_MESSAGE)
      outcome(:needs_review, claim, error: REVIEW_MESSAGE)
    end

    def failure(claim, kind, message)
      log_failed!(claim, message)
      outcome(kind, claim, error: message)
    end

    def log_failed!(claim, message)
      with_service_tenant do
        ClaimSubmission.transaction(requires_new: true) do
          log_claim_status!(claim, status: "failed", error: message)
        end
      end
    end

    # The claim write already rolled back. A second failure here must not
    # escape check_all. CrossTenantAccessError is not a logging failure of
    # that kind and still raises.
    def log_failed_quietly(claim, message)
      log_failed!(claim, message)
    rescue CrossTenantAccessError
      raise
    rescue StandardError
      nil
    end

    def sync_claim!(claim)
      with_service_tenant { claim.reload }
    end

    def poll_decision(kind, attrs: nil, error: nil, reason: nil)
      PollDecision.new(kind: kind, attrs: attrs, error: error, reason: reason)
    end

    def poll_kind(claim, attrs)
      changed = attrs.any? { |key, value| key != :last_checked_at && claim.public_send(key) != value }
      changed ? :updated : :unchanged
    end

    def pollable?(claim)
      claim.claim_identifier.present? && claim.pending?
    end

    def log_claim_status!(claim, status:, error: nil)
      BillingTransaction.log_transaction!(
        tenant: claim.tenant_identifier,
        facility: claim.facility_identifier,
        type: "claim_status",
        reference: claim.claim_identifier,
        patient: claim.patient_identifier,
        status: status,
        error: error
      )
    end

    def due_claims(max_age)
      scope = ClaimSubmission.needs_status_check(max_age)
      scope = scope.for_facility(facility) if facility
      scope.to_a
    end

    # Class name only. Exception#to_s and #message repeat the detail text
    # and must not be stored.
    def safe_error_name(error)
      name = error.class.name
      name.is_a?(String) && !name.empty? ? name : ADAPTER_ERROR
    end

    def outcome(kind, claim, error: nil, reason: nil)
      Outcome.new(kind: kind, claim: claim, error: error, reason: reason)
    end
  end
end
