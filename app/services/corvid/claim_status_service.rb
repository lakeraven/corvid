# frozen_string_literal: true

module Corvid
  # Polls claim status through a Billing::ClearinghouseAdapter.
  #
  # The claim's persisted tenant, and its facility when this service was
  # given one, are checked before the adapter is called. Only a pending
  # claim with an identifier is polled. Accepted, rejected, and denied
  # reports record that status. Pending records the poll time and leaves
  # status as it is. Paid records integer cents and, when the report has
  # them, the adjustment and paid date. A paid report without
  # paid_amount_cents, anything that is not a ClaimStatusReport, and a
  # not_found or unavailable report leave the claim row unchanged,
  # including last_checked_at. Adapter StandardError and Timeout::Error
  # do the same. The stored error is a fixed message or the exception
  # class name, never the exception message.
  #
  # A determined poll (:updated or :unchanged) writes the claim and a
  # completed claim_status BillingTransaction in one transaction, through
  # ClaimSubmission#record_status_poll! so the PRC submission gate still
  # applies. An undetermined poll logs a failed claim_status transaction
  # and does not write the claim. Database work runs inside the service
  # tenant.
  class ClaimStatusService
    include ExplicitTenantScope

    Outcome = Data.define(:kind, :claim, :error, :reason)

    NOT_FOUND_MESSAGE = "Claim not found"
    UNAVAILABLE_MESSAGE = "Claim status unavailable"
    REVIEW_MESSAGE = "Claim status needs review"
    PAID_AMOUNT_MISSING = "Paid amount missing"
    ADAPTER_ERROR = "StandardError"

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil, adapter:)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      raise ArgumentError, "adapter is required" if adapter.nil?

      @adapter = adapter
    end

    def check(claim)
      guard_referral!(claim)
      return outcome(:skipped, claim) unless pollable?(claim)

      report, error_name = read_adapter(claim)
      return failure(claim, :retry, error_name) if error_name

      apply_report(claim, report)
    end

    def check_all(max_age: 1.hour)
      with_service_tenant { due_claims(max_age).map { |claim| check(claim) } }
    end

    private

    def pollable?(claim)
      claim.claim_identifier.present? && claim.pending?
    end

    def read_adapter(claim)
      [ @adapter.check_status(claim.claim_identifier), nil ]
    rescue StandardError => error
      [ nil, safe_error_name(error) ]
    end

    def apply_report(claim, report)
      return failure(claim, :needs_review, REVIEW_MESSAGE) unless report.is_a?(Billing::ClaimStatusReport)
      return failure(claim, :not_found, NOT_FOUND_MESSAGE) if report.not_found?
      return failure(claim, :retry, UNAVAILABLE_MESSAGE) if report.unavailable?
      return failure(claim, :needs_review, REVIEW_MESSAGE) unless report.found?

      write_found(claim, report)
    end

    def write_found(claim, report)
      case report.status
      when "pending"
        commit(claim, { last_checked_at: Time.current }, report.reason)
      when "paid"
        commit_paid(claim, report)
      when "accepted", "rejected", "denied"
        commit(claim, { status: report.status, last_checked_at: Time.current }, report.reason)
      else
        failure(claim, :needs_review, REVIEW_MESSAGE)
      end
    end

    def commit_paid(claim, report)
      cents = report.paid_amount_cents
      adjustment = report.adjustment_amount_cents
      return failure(claim, :needs_review, PAID_AMOUNT_MISSING) unless integer_cents?(cents)
      return failure(claim, :needs_review, REVIEW_MESSAGE) unless optional_cents?(adjustment)

      commit(claim, paid_attributes(report, cents, adjustment), report.reason)
    end

    def paid_attributes(report, cents, adjustment)
      attrs = { status: "paid", paid_amount_cents: cents, last_checked_at: Time.current }
      attrs[:adjustment_amount_cents] = adjustment unless adjustment.nil?
      attrs[:paid_date] = report.paid_date unless report.paid_date.nil?
      attrs
    end

    def commit(claim, attrs, reason)
      kind = poll_kind(claim, attrs)
      with_service_tenant do
        ClaimSubmission.transaction(requires_new: true) do
          claim.record_status_poll!(attrs)
          log_claim_status!(claim, status: "completed")
        end
      end
      outcome(kind, claim, reason: reason)
    end

    def poll_kind(claim, attrs)
      changed = attrs.any? { |key, value| key != :last_checked_at && claim.public_send(key) != value }
      changed ? :updated : :unchanged
    end

    def failure(claim, kind, message)
      with_service_tenant do
        ClaimSubmission.transaction(requires_new: true) do
          log_claim_status!(claim, status: "failed", error: message)
        end
      end
      outcome(kind, claim, error: message)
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

    def integer_cents?(value)
      value.is_a?(Integer) && !value.negative?
    end

    def optional_cents?(value)
      value.nil? || integer_cents?(value)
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
