# frozen_string_literal: true

module Corvid
  # Syncs committee review decisions to the EHR via adapter.
  #
  # Per #222 / ADR 0005: the adapter is injected per-instance rather
  # than reached via the `Corvid.adapter` global. The class-method form
  # accepts an `adapter:` kwarg (defaulting to `Corvid.adapter`) so
  # existing call sites keep working while tests and per-tenant code
  # paths can swap in their own adapters without mutating global state.
  class CommitteeReviewSyncService
    def initialize(adapter: Corvid.adapter)
      @adapter = adapter
    end

    def sync_decision(committee_review)
      return { success: false, error: "Cannot sync pending decision" } if committee_review.pending?
      return { success: false, error: "Missing referral IEN" } if missing_referral_identifier?(committee_review)

      blocked = blocked_authorization_result(committee_review)
      return blocked if blocked

      prc_referral = committee_review.prc_referral
      identifier = prc_referral.referral_identifier
      params = build_update_params(committee_review)

      result = update_ehr(identifier, params)
      return adapter_failure_result(result) unless result.success?

      build_success_result(committee_review).merge(adapter_result: result)
    rescue => e
      { success: false, error: Corvid.sanitize_phi(e.message) }
    end

    # KNOWN LIMITATION (#264): apply_to_referral! drives AASM transitions
    # whose after callbacks call Corvid.adapter.update_referral directly.
    # Re-verification inside apply uses the injected @adapter (ADR 0005).
    # The EHR status sync in those after callbacks does not, until #264.
    #
    # Apply locally first. Sync the decision to the EHR only once the
    # referral has reached that state, so APPROVED is never written
    # while the referral stays put. A refusal arrives as
    # AASM::InvalidTransition (converted to AuthorizationBlockedError
    # for approvals; caught by apply_referral!'s rescue for denied or
    # deferred). AuthorizationBlockedError returns blocked with
    # backend_synced false and does not call sync_decision. Denied and
    # deferred are not authorizations, so that rescued refusal still
    # syncs. A failed EHR sync after a successful apply stays
    # sync_pending.
    def sync_and_apply!(committee_review)
      referral_updated = apply_referral!(committee_review)
      backend_synced = false
      if referral_updated || !committee_review.approved_or_modified?
        backend_synced = sync_decision(committee_review)[:success]
      end
      apply_result(backend_synced, referral_updated)
    rescue AuthorizationBlockedError => e
      apply_blocked(e.blockers, backend_synced: false)
    end

    # Class-method shims for backward compatibility. Existing callers
    # `Corvid::CommitteeReviewSyncService.sync_decision(review)` keep
    # working unchanged; new callers can pass `adapter:` to inject.
    class << self
      def sync_decision(committee_review, adapter: Corvid.adapter)
        new(adapter: adapter).sync_decision(committee_review)
      end

      def sync_and_apply!(committee_review, adapter: Corvid.adapter)
        new(adapter: adapter).sync_and_apply!(committee_review)
      end
    end

    private

    # Denied and deferred are not authorizations, so they still sync.
    # Approved and modified share PrcReferral#committee_approval_blockers
    # with apply, so the two paths cannot disagree (ADR 0003).
    def blocked_authorization_result(committee_review)
      return unless committee_review.approved_or_modified?

      referral = committee_review.prc_referral
      refresh_alternate_resources(referral)
      blockers = blockers_after_refresh(referral)
      return if blockers.empty?

      { success: false, blocked: true, blockers: blockers }
    end

    # An authorized referral is already decided; refreshing it would change
    # the answers a completed authorization relied on. Re-verification uses
    # the injected adapter (ADR 0005). The model skips states authorize
    # cannot leave, so cancelled, denied, and draft make no payer call.
    def refresh_alternate_resources(referral)
      return if referral.authorized?

      referral.reverify_alternate_resources_for_decision(adapter: @adapter)
    end

    def blockers_after_refresh(referral)
      blockers = referral.committee_approval_blockers
      return blockers if blockers.any? || referral.authorized? || referral.alternate_resources_exhausted?

      [ "referral: #{referral.status}" ]
    end

    def apply_blocked(blockers, backend_synced: false)
      {
        success: false,
        backend_synced: backend_synced,
        referral_updated: false,
        blocked: true,
        blockers: blockers
      }
    end

    def apply_result(backend_synced, referral_updated)
      {
        success: backend_synced && referral_updated,
        backend_synced: backend_synced,
        referral_updated: referral_updated,
        sync_pending: !backend_synced
      }
    end

    # Updated only when the referral actually reached the decision's
    # state. A refusal arrives as AASM::InvalidTransition (converted to
    # AuthorizationBlockedError for approvals; caught by
    # apply_referral!'s rescue for denied or deferred) and must not
    # look like success.
    def apply_referral!(committee_review)
      committee_review.apply_to_referral!(adapter: @adapter)
      referral_reached_decision?(committee_review)
    rescue AuthorizationBlockedError
      raise
    rescue => e
      Rails.logger.warn("CommitteeReviewSyncService: apply_to_referral! failed: #{Corvid.sanitize_phi(e.message)}")
      false
    end

    def referral_reached_decision?(committee_review)
      referral = committee_review.prc_referral
      case committee_review.decision
      when "approved", "modified" then referral.authorized?
      when "denied" then referral.denied?
      when "deferred" then referral.deferred?
      else false
      end
    end

    def missing_referral_identifier?(committee_review)
      committee_review.prc_referral&.referral_identifier.blank?
    end

    def build_update_params(committee_review)
      case committee_review.decision
      when "approved", "modified"
        # The EHR/adapter wire format takes a numeric amount, not a Money;
        # convert at the boundary per ADR 0004.
        { committee_decision: "APPROVED", approved_amount: committee_review.approved_amount&.to_d, reviewer_identifier: committee_review.reviewer_identifier }
      when "denied"
        { committee_decision: "DENIED", reviewer_identifier: committee_review.reviewer_identifier }
      when "deferred"
        { committee_decision: "DEFERRED", reviewer_identifier: committee_review.reviewer_identifier }
      else
        {}
      end
    end

    # Only the exact object true is success. nil, false, and any other
    # return, including a truthy hash, fail closed.
    def update_ehr(identifier, params)
      AdapterResult.from_write(
        @adapter.update_referral(identifier, params),
        operation: :update_referral
      )
    rescue StandardError => error
      AdapterResult.from_exception(error, operation: :update_referral)
    end

    def adapter_failure_result(result)
      Rails.logger.warn(result.to_log_h)
      {
        success: false,
        error: adapter_failure_error(result),
        code: result.code,
        retryable: result.retryable,
        adapter_result: result
      }
    end

    def adapter_failure_error(result)
      return Corvid.sanitize_phi(result.message.to_s) if result.code == :exception

      "Backend update failed"
    end

    def build_success_result(committee_review)
      result = {
        success: true,
        synced_at: Time.current,
        committee_date: committee_review.committee_date
      }

      case committee_review.decision
      when "approved", "modified"
        result[:backend_status] = "AUTHORIZED"
        # synced_amount is part of the result struct surface, not the
        # internal Money type — emit numeric for downstream callers.
        result[:synced_amount] = committee_review.approved_amount&.to_d
      when "denied"
        result[:backend_status] = "DENIED"
        result[:denial_reason] = @adapter.fetch_text(committee_review.rationale_token) if committee_review.rationale_token.present?
      when "deferred"
        result[:backend_status] = "PENDING"
        result[:defer_reason] = @adapter.fetch_text(committee_review.rationale_token) if committee_review.rationale_token.present?
      end

      # Count synced items
      result[:conditions_synced] = count_token_items(committee_review.conditions_token)
      result[:attendees_synced] = count_token_items(committee_review.attendees_token)

      result
    end

    def count_token_items(token)
      return 0 unless token.present?
      data = @adapter.fetch_text(token)
      data.is_a?(Array) ? data.size : 0
    rescue
      0
    end
  end
end
