# frozen_string_literal: true

module Corvid
  # Polls claim status through a Billing::ClearinghouseAdapter.
  #
  # Eligibility and the identifier sent to the adapter come from the
  # persisted row, read with the tenant and facility guard, not from
  # unsaved attributes. A direct check of another tenant's or facility's
  # claim raises CrossTenantAccessError. check_all refuses a conflicting
  # ambient tenant, then skips a row that is already gone or out of scope.
  #
  # A report that can be recorded locks the row and loads it fresh. The
  # poll is skipped when that row is no longer submitted or accepted, no
  # longer carries the polled identifier, or has left this service's
  # scope. Nothing is written. Those checks — before the adapter, and on
  # the locked row — are the only :skipped paths.
  #
  # Accepted, rejected, and denied record that status unless the locked
  # row already stores a remittance. Pending records the poll time and
  # leaves status unchanged, including when a remittance is stored. Paid
  # requires a positive paid_amount_cents. On the locked row a paid
  # report is checked against the billed amount before any remittance
  # rule. A nil billed amount is needs_review ("Billed amount missing").
  # A paid amount above the billed amount is needs_review ("Paid amount
  # exceeds billed amount"). Neither writes the claim; both log a failed
  # claim_status audit. A stored remittance is any non-nil paid amount,
  # adjustment, or paid date. A poll never fills a remittance's empty
  # field. A paid report conflicts when any of those three fields differs
  # from the stored value, including a nil stored field against a reported
  # value and a reported nil against a stored value. That conflict, and an
  # accepted, rejected, or denied report while a remittance is stored, are
  # :remittance_kept. That kind writes only last_checked_at and one
  # completed claim_status audit whose error is "Remittance kept; status
  # poll disagreed". It does not log a failure. A paid report that agrees
  # with every stored payment field is recorded as paid. A non-report and
  # not_found leave the row unchanged.
  # Unavailable, and StandardError or Timeout::Error from the adapter,
  # are retry. ScriptError, including NotImplementedError and LoadError,
  # is needs_review. The stored error is a fixed message or the exception
  # class name, never the exception message.
  #
  # :updated, :unchanged, and :remittance_kept write the locked claim and
  # a completed claim_status BillingTransaction in one transaction,
  # through ClaimSubmission#record_status_poll!. The model enforces the
  # billed cap on any passed paid amount and the remittance rule too.
  # :not_found, :retry, and :needs_review log a failed claim_status
  # transaction and do not write the claim. That kind is kept when the
  # row is deleted or leaves scope during the poll. The failed audit uses
  # the service tenant and the facility, claim, and patient identifiers
  # verified at the start. A StandardError from the write rolls the row
  # back and becomes needs_review. A StandardError while logging the
  # failure still returns the outcome. After that transaction the caller's
  # object is reloaded when the read succeeds; a StandardError from the
  # reload keeps a determined kind and does not stop check_all.
  # CrossTenantAccessError still raises on a direct check. Database work
  # runs inside the service tenant.
  class ClaimStatusService
    include ExplicitTenantScope

    Outcome = Data.define(:kind, :claim, :error, :reason)
    PollDecision = Data.define(:kind, :attrs, :error, :reason)
    # Persisted status is for eligibility. Audits use the identifiers.
    VerifiedIdentity = Data.define(
      :tenant_identifier,
      :facility_identifier,
      :claim_identifier,
      :patient_identifier,
      :status
    )

    PERSISTED_COLUMNS = %i[
      tenant_identifier facility_identifier claim_identifier patient_identifier status
    ].freeze
    PAYMENT_FIELDS = %i[paid_amount_cents adjustment_amount_cents paid_date].freeze
    DETERMINED = %i[updated unchanged remittance_kept].freeze

    NOT_FOUND_MESSAGE = "Claim not found"
    UNAVAILABLE_MESSAGE = "Claim status unavailable"
    REVIEW_MESSAGE = "Claim status needs review"
    PAID_AMOUNT_MISSING = "Paid amount missing"
    BILLED_AMOUNT_MISSING = "Billed amount missing"
    PAID_EXCEEDS_BILLED = "Paid amount exceeds billed amount"
    REMITTANCE_KEPT_MESSAGE = "Remittance kept; status poll disagreed"
    NOT_IMPLEMENTED_MESSAGE = "Claim status is not implemented"
    ADAPTER_ERROR = "StandardError"
    NOT_IMPLEMENTED = :not_implemented

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil, adapter:)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      raise ArgumentError, "adapter is required" if adapter.nil?

      @adapter = adapter
    end

    def check(claim)
      guard_referral!(claim)
      identity = verified_identity(claim)
      return outcome(:skipped, claim) unless eligible?(identity)

      deliver(claim, identity, read_adapter(identity.claim_identifier))
    end

    def check_all(max_age: 1.hour)
      guard_ambient_tenant!
      with_service_tenant { due_claims(max_age).map { |claim| check_in_batch(claim) } }
    end

    private

    def verified_identity(claim)
      row = persisted_values(claim)
      return unless row && scoped_row?(row)

      VerifiedIdentity.new(
        tenant_identifier: tenant,
        facility_identifier: row[:facility_identifier],
        claim_identifier: row[:claim_identifier],
        patient_identifier: row[:patient_identifier],
        status: row[:status]
      )
    end

    def persisted_values(claim)
      values = ClaimSubmission.unscoped.where(id: claim.id).pick(*PERSISTED_COLUMNS)
      PERSISTED_COLUMNS.zip(values).to_h if values
    end

    def deliver(claim, identity, report)
      refusal = refusal_for(report)
      return failure(claim, identity, refusal.kind, refusal.error) if refusal

      commit_found(claim, identity, report)
    end

    def refusal_for(report)
      transport_refusal(report) || report_refusal(report)
    end

    def transport_refusal(report)
      return poll_decision(:needs_review, error: NOT_IMPLEMENTED_MESSAGE) if report == NOT_IMPLEMENTED
      return poll_decision(:retry, error: safe_error_name(report)) if report.is_a?(StandardError)

      nil
    end

    def report_refusal(report)
      return poll_decision(:needs_review, error: REVIEW_MESSAGE) unless report.is_a?(Billing::ClaimStatusReport)
      return poll_decision(:not_found, error: NOT_FOUND_MESSAGE) if report.not_found?
      return poll_decision(:retry, error: UNAVAILABLE_MESSAGE) if report.unavailable?
      return poll_decision(:needs_review, error: REVIEW_MESSAGE) unless report.found?
      return poll_decision(:needs_review, error: PAID_AMOUNT_MISSING) if unpaid?(report)

      nil
    end

    def unpaid?(report)
      report.status == "paid" && !positive_cents?(report.paid_amount_cents)
    end

    def read_adapter(polled_identifier)
      @adapter.check_status(polled_identifier)
    rescue ScriptError
      NOT_IMPLEMENTED
    rescue StandardError => error
      error
    end

    def check_in_batch(claim)
      return outcome(:skipped, claim) unless batch_claim_in_scope?(claim)

      check(claim)
    rescue CrossTenantAccessError, ActiveRecord::RecordNotFound
      outcome(:skipped, claim)
    end

    def batch_claim_in_scope?(claim)
      row = persisted_values(claim)
      row && scoped_row?(row)
    end

    def commit_found(claim, identity, report)
      decision = locked_write(claim, identity, report)
      return decision if decision.is_a?(Outcome)

      finish_decision(claim, identity, decision)
    end

    def locked_write(claim, identity, report)
      write_locked(claim, identity, report)
    rescue CrossTenantAccessError
      raise
    rescue ActiveRecord::RecordNotFound
      outcome(:skipped, claim)
    rescue StandardError
      finish_failed_write(claim, identity)
    end

    def write_locked(claim, identity, report)
      decision = nil
      with_service_tenant do
        ClaimSubmission.transaction(requires_new: true) do
          # Fresh row. claim.lock! would keep the caller's unsaved attributes.
          locked = ClaimSubmission.lock.find(claim.id)
          decision = locked_decision(locked, identity, report)
          persist_locked!(locked, decision) if determined?(decision)
        end
      end
      decision
    end

    def locked_decision(locked, identity, report)
      return poll_decision(:skipped) unless still_polled?(locked, identity)

      decision_for(locked, report)
    end

    def still_polled?(locked, identity)
      identifiers_in_scope?(locked.tenant_identifier, locked.facility_identifier) &&
        locked.claim_identifier == identity.claim_identifier &&
        pollable_status?(locked.status)
    end

    def decision_for(locked, report)
      case report.status
      when "pending"
        timed_decision(locked, report)
      when "paid"
        paid_decision(locked, report)
      when "accepted", "rejected", "denied"
        reported_status_decision(locked, report)
      else
        poll_decision(:needs_review, error: REVIEW_MESSAGE)
      end
    end

    def reported_status_decision(locked, report)
      return remittance_kept_decision(report) if remittance_stored?(locked)

      timed_decision(locked, report, status: report.status)
    end

    def timed_decision(locked, report, status: nil)
      attrs = { last_checked_at: Time.current }
      attrs[:status] = status if status
      poll_decision(poll_kind(locked, attrs), attrs: attrs, reason: report.reason)
    end

    # Billed amount first, then a stored remittance. Both use the locked row.
    def paid_decision(locked, report)
      refusal = billed_refusal(locked, report)
      return refusal if refusal
      return remittance_kept_decision(report) if stored_payment_conflict?(locked, report)

      record_paid_decision(locked, report)
    end

    def billed_refusal(locked, report)
      billed = locked.billed_amount_cents
      return poll_decision(:needs_review, error: BILLED_AMOUNT_MISSING) if billed.nil?
      return unless paid_above_billed?(report, billed)

      poll_decision(:needs_review, error: PAID_EXCEEDS_BILLED)
    end

    def paid_above_billed?(report, billed)
      report.paid_amount_cents > billed
    end

    def remittance_stored?(locked)
      PAYMENT_FIELDS.any? { |field| !locked.public_send(field).nil? }
    end

    def remittance_kept_decision(report)
      poll_decision(
        :remittance_kept,
        attrs: { last_checked_at: Time.current },
        error: REMITTANCE_KEPT_MESSAGE,
        reason: report.reason
      )
    end

    def record_paid_decision(locked, report)
      attrs = paid_attributes(report)
      poll_decision(poll_kind(locked, attrs), attrs: attrs, reason: report.reason)
    end

    # With a stored remittance, every payment field is compared. A nil
    # stored field and a reported value differ, so a poll cannot fill an
    # empty field. A reported nil and a stored value differ too. Equal
    # values are not a conflict. With no remittance, nothing conflicts.
    def stored_payment_conflict?(locked, report)
      return false unless remittance_stored?(locked)

      PAYMENT_FIELDS.any? { |field| payment_field_differs?(locked, report, field) }
    end

    def payment_field_differs?(locked, report, field)
      locked.public_send(field) != report.public_send(field)
    end

    def positive_cents?(value)
      value.is_a?(Integer) && value.positive?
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
      log_claim_status!(
        identity_from_record(locked),
        status: "completed",
        error: completed_audit_error(decision)
      )
    end

    def completed_audit_error(decision)
      REMITTANCE_KEPT_MESSAGE if remittance_kept?(decision)
    end

    def remittance_kept?(decision)
      decision.kind == :remittance_kept
    end

    def determined?(decision)
      DETERMINED.include?(decision.kind)
    end

    # :remittance_kept carries an error for the outcome and the completed
    # audit. It is already persisted, so it must not take the failure path.
    def finish_decision(claim, identity, decision)
      sync_caller(claim)
      return remittance_kept_outcome(claim, decision) if remittance_kept?(decision)
      return failure(claim, identity, decision.kind, decision.error) if decision.error

      outcome(decision.kind, claim, reason: decision.reason)
    end

    def remittance_kept_outcome(claim, decision)
      outcome(decision.kind, claim, error: REMITTANCE_KEPT_MESSAGE, reason: decision.reason)
    end

    def finish_failed_write(claim, identity)
      sync_caller(claim)
      failure(claim, identity, :needs_review, REVIEW_MESSAGE)
    end

    # The write has already committed or rolled back. A failed reload must
    # not change the outcome or escape into check_all.
    def sync_caller(claim)
      with_service_tenant { claim.reload }
    rescue CrossTenantAccessError
      raise
    rescue StandardError
      nil
    end

    def failure(claim, identity, kind, message)
      log_failed_quietly(identity, message)
      outcome(kind, claim, error: message)
    end

    def log_failed!(identity, message)
      with_service_tenant do
        ClaimSubmission.transaction(requires_new: true) do
          log_claim_status!(identity, status: "failed", error: message)
        end
      end
    end

    # A second failure must not escape check or check_all.
    # CrossTenantAccessError still raises.
    def log_failed_quietly(identity, message)
      log_failed!(identity, message)
    rescue CrossTenantAccessError
      raise
    rescue StandardError
      nil
    end

    def poll_decision(kind, attrs: nil, error: nil, reason: nil)
      PollDecision.new(kind: kind, attrs: attrs, error: error, reason: reason)
    end

    def poll_kind(record, attrs)
      changed = attrs.any? { |key, value| key != :last_checked_at && record.public_send(key) != value }
      changed ? :updated : :unchanged
    end

    def eligible?(identity)
      return false unless identity

      identity.claim_identifier.present? && pollable_status?(identity.status)
    end

    def pollable_status?(status)
      ClaimSubmission::POLLABLE_STORED_STATUSES.include?(status)
    end

    def log_claim_status!(source, status:, error: nil)
      BillingTransaction.log_transaction!(
        tenant: source.tenant_identifier,
        facility: source.facility_identifier,
        type: "claim_status",
        reference: source.claim_identifier,
        patient: source.patient_identifier,
        status: status,
        error: error
      )
    end

    def identity_from_record(record)
      VerifiedIdentity.new(
        tenant_identifier: record.tenant_identifier,
        facility_identifier: record.facility_identifier,
        claim_identifier: record.claim_identifier,
        patient_identifier: record.patient_identifier,
        status: record.status
      )
    end

    def scoped_row?(row)
      identifiers_in_scope?(row[:tenant_identifier], row[:facility_identifier])
    end

    def identifiers_in_scope?(persisted_tenant, persisted_facility)
      tenant_in_scope?(persisted_tenant) && facility_in_scope?(persisted_facility)
    end

    def tenant_in_scope?(persisted_tenant)
      persisted_tenant.present? && persisted_tenant == tenant
    end

    def facility_in_scope?(persisted_facility)
      return true unless facility

      persisted_facility.present? && persisted_facility == facility
    end

    def due_claims(max_age)
      scope = ClaimSubmission.needs_status_check(max_age)
      scope = scope.for_facility(facility) if facility
      scope.order(:id).to_a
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
