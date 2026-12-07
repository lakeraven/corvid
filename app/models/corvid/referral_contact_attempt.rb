# frozen_string_literal: true

module Corvid
  # One attempt to reach a client about a PRC referral: when, by which
  # channel, what happened, and which staff member confirmed it. Codes only,
  # so the table adds no free-text PHI surface.
  #
  # Append-only. A correction is a new attempt that names the one it
  # corrects through corrects_attempt; the original row is never edited or
  # deleted. Recording an attempt never changes the referral's status or
  # fulfilment, and no attempt row means no attempt is known, never a
  # default outcome.
  class ReferralContactAttempt < ::ActiveRecord::Base
    self.table_name = "corvid_referral_contact_attempts"

    include TenantScoped

    # Same sets as the corvid_contact_attempts_*_check constraints (ADR 0002).
    CHANNELS = %w[phone text mail in_person outreach_app portal].freeze
    OUTCOMES = %w[reached reached_declined not_reached wrong_number].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    belongs_to :corrects_attempt, class_name: "Corvid::ReferralContactAttempt", optional: true

    validates :channel, inclusion: { in: CHANNELS }
    validates :outcome, inclusion: { in: OUTCOMES }
    validates :attempted_at, presence: true
    validates :confirmed_by_identifier, presence: true
    validate :prc_referral_in_same_tenant
    validate :corrects_attempt_on_same_referral

    # id breaks ties on attempted_at, so the later-recorded attempt is the
    # latest when two share a time.
    scope :chronological, -> { order(attempted_at: :asc, id: :asc) }
    scope :reverse_chronological, -> { order(attempted_at: :desc, id: :desc) }

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    private

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end

    # The corrected attempt is loaded through the tenant default scope, so an
    # id from another tenant resolves to nothing and is refused here.
    def corrects_attempt_on_same_referral
      return if corrects_attempt_id.nil? && corrects_attempt.nil?

      target = corrects_attempt
      if target.nil? || target.tenant_identifier != tenant_identifier || target.prc_referral_id != prc_referral_id
        errors.add(:corrects_attempt, "must be an attempt on the same referral")
      end
    end
  end
end
