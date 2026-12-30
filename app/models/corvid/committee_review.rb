# frozen_string_literal: true

module Corvid
  class CommitteeReview < Corvid::ApplicationRecord
    self.table_name = "corvid_committee_reviews"

    include TenantScoped
    include CurrencyImmutable

    monetize :approved_amount_cents, with_model_currency: :currency_iso, allow_nil: true
    monetize :requested_amount_cents, with_model_currency: :currency_iso, allow_nil: true

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    enum :decision, {
      pending: "pending",
      approved: "approved",
      denied: "denied",
      deferred: "deferred",
      modified: "modified"
    }

    validates :committee_date, presence: true
    validates :rationale_token, presence: true, if: -> { denied? || deferred? }
    validates :approved_amount, presence: true, if: -> { approved? || modified? }
    validates :appeal_instructions_token, presence: true, if: :denied?

    scope :upcoming, -> { where(decision: "pending").where("committee_date >= ?", Date.current) }
    scope :finalized, -> { where.not(decision: "pending") }
    scope :chronological, -> { order(committee_date: :asc) }
    scope :reverse_chronological, -> { order(committee_date: :desc) }
    scope :for_date, ->(date) { where(committee_date: date) }
    scope :decided, -> { where.not(decision: "pending") }
    scope :pending_decision, -> { where(decision: "pending") }

    before_save :set_appeal_deadline, if: -> { denied? && appeal_deadline.blank? }

    def self.upcoming_reviews(days: 7)
      pending_decision
        .where("committee_date >= ? AND committee_date <= ?", Date.current, Date.current + days.days)
    end

    def self.requires_committee_review?(referral)
      threshold =
        if referral.respond_to?(:committee_threshold)
          referral.committee_threshold
        else
          CommitteeEligibilityPolicy::DEFAULT_THRESHOLD
        end
      # estimated_cost is now a Money; coerce to BigDecimal-of-dollars for
      # comparison against the numeric threshold. Multi-currency thresholds
      # would belong on the tenant config alongside default_currency_iso —
      # not yet a real requirement.
      cost_dollars = referral.estimated_cost ? referral.estimated_cost.to_d : 0

      CommitteeEligibilityPolicy.new(
        cost: cost_dollars,
        priority: referral.medical_priority,
        flagged: referral.respond_to?(:flagged_for_review?) && referral.flagged_for_review?,
        threshold: threshold
      ).required?
    end

    def reviewer
      Corvid.adapter.find_practitioner(reviewer_identifier) if reviewer_identifier.present?
    end

    def finalized?
      !pending?
    end

    def approved_or_modified?
      approved? || modified?
    end

    def requires_followup?
      deferred? || modified?
    end

    def decision_summary
      case decision
      when "pending"  then "Pending committee review"
      when "approved" then "Approved - $#{approved_amount}"
      when "denied"   then "Denied"
      when "deferred" then "Deferred"
      when "modified" then "Approved with modifications - $#{approved_amount}"
      end
    end

    def summary
      parts = [ "Committee Review — #{committee_date}" ]
      parts << "Decision: #{decision_summary}"
      parts << "Attendees: #{attendees_count}" if attendees_count > 0
      parts << "Documents: #{documents_reviewed_count}" if documents_reviewed_count > 0
      parts << "Conditions: #{conditions_count}" if conditions_count > 0
      parts.join(" | ")
    end

    def attendees_count
      attendees_data.size
    end

    def documents_reviewed_count
      documents_reviewed_data.size
    end

    def conditions_count
      conditions_data.size
    end

    # adapter defaults to Corvid.adapter. CommitteeReviewSyncService passes
    # its injected adapter so this re-verification does not use the global
    # (ADR 0005). Model callers that omit it stay on Corvid.adapter (#264).
    # A denied or deferred decision on a referral that cannot take that
    # event raises AASM::InvalidTransition.
    def apply_to_referral!(adapter: Corvid.adapter)
      return if pending?

      case decision
      when "approved", "modified" then authorize_exhausted_referral!(adapter: adapter)
      when "denied"               then Corvid::ReferralWorkflow.new(prc_referral).fire!(:mark_denied)
      when "deferred"             then Corvid::ReferralWorkflow.new(prc_referral).fire!(:mark_deferred)
      end
    end

    private

    # PRC pays last, and only from a state that can authorize. An
    # already authorized referral is a no-op. fire! raises
    # AASM::InvalidTransition when authorize is refused, and returns
    # false when the record cannot be saved (whiny_persistence is off).
    # Either way raise with the blockers, or the state name when that
    # list is empty, so neither looks like success.
    def authorize_exhausted_referral!(adapter:)
      return if prc_referral.authorized?

      prc_referral.reverify_alternate_resources_for_decision(adapter: adapter)
      blockers = prc_referral.committee_approval_blockers
      raise AuthorizationBlockedError.new(blockers) if blockers.any?

      authorized = false
      begin
        authorized = Corvid::ReferralWorkflow.new(prc_referral).fire!(:authorize)
      rescue AASM::InvalidTransition
        authorized = false
      end
      return if authorized

      raise_authorization_blocked!
    end

    def raise_authorization_blocked!
      blockers = prc_referral.committee_approval_blockers
      blockers = [ "referral: #{prc_referral.status}" ] if blockers.empty?
      raise AuthorizationBlockedError.new(blockers)
    end

    def attendees_data
      return [] unless attendees_token.present?
      result = Corvid.adapter.fetch_text(attendees_token)
      result.is_a?(Array) ? result : []
    rescue
      []
    end

    def documents_reviewed_data
      return [] unless documents_reviewed_token.present?
      result = Corvid.adapter.fetch_text(documents_reviewed_token)
      result.is_a?(Array) ? result : []
    rescue
      []
    end

    def conditions_data
      return [] unless conditions_token.present?
      result = Corvid.adapter.fetch_text(conditions_token)
      result.is_a?(Array) ? result : []
    rescue
      []
    end

    def set_appeal_deadline
      self.appeal_deadline = committee_date + 30.days
    end
  end
end
