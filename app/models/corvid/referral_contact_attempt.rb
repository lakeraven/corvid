# frozen_string_literal: true

module Corvid
  # One attempt to reach a client about a PRC referral: when, by which
  # channel, what happened, and which staff member confirmed it. Codes only,
  # so the table adds no free-text PHI surface.
  #
  # Append-only. A correction is a new attempt that names the one it
  # corrects through corrects_attempt; the original row is never edited or
  # deleted. An attempt is corrected at most once (also a unique index), so
  # corrections form a single chain and a corrected attempt is superseded:
  # it no longer counts as the referral's latest outcome, whatever the dates.
  #
  # Inputs fail closed: an attempt dated in the future beyond clock skew, or
  # an appointment date that does not parse, is refused rather than stored
  # as a guess or a blank. Recording an attempt never changes the referral's status or
  # fulfilment, and no attempt row means no attempt is known, never a
  # default outcome.
  class ReferralContactAttempt < ::ActiveRecord::Base
    self.table_name = "corvid_referral_contact_attempts"

    include TenantScoped

    # Same sets as the corvid_contact_attempts_*_check constraints (ADR 0002).
    CHANNELS = %w[phone text mail in_person outreach_app portal].freeze
    OUTCOMES = %w[reached reached_declined not_reached wrong_number].freeze

    # How far ahead of the server clock attempted_at may be, to allow for
    # skew between the recording device and the server. Anything later is a
    # mistyped date, not an attempt that happened.
    FUTURE_TOLERANCE = 5.minutes

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    belongs_to :corrects_attempt, class_name: "Corvid::ReferralContactAttempt", optional: true

    validates :channel, inclusion: { in: CHANNELS }
    validates :outcome, inclusion: { in: OUTCOMES }
    validates :attempted_at, presence: true
    validates :confirmed_by_identifier, presence: true
    validate :prc_referral_in_same_tenant
    validate :attempted_at_not_in_future
    validate :appointment_on_parseable
    validate :corrects_attempt_on_same_referral
    validate :corrects_attempt_not_already_corrected

    # id breaks ties on attempted_at, so the later-recorded attempt is the
    # latest when two share a time.
    scope :chronological, -> { order(attempted_at: :asc, id: :asc) }
    scope :reverse_chronological, -> { order(attempted_at: :desc, id: :desc) }

    # Attempts no other attempt corrects. Within a referral this is the
    # attempts that still stand; a corrected attempt is superseded by its
    # correction. The subquery is filtered to non-null so NOT IN never
    # meets a NULL and silently matches nothing.
    scope :not_superseded, lambda {
      where.not(id: unscoped.where.not(corrects_attempt_id: nil).select(:corrects_attempt_id))
    }

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    private

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end

    def attempted_at_not_in_future
      return if attempted_at.nil?
      return if attempted_at <= Time.current + FUTURE_TOLERANCE

      errors.add(:attempted_at, "cannot be in the future")
    end

    # A value that does not cast to a date reads back as nil; refuse it
    # rather than store the attempt as if no appointment were given.
    def appointment_on_parseable
      return unless appointment_on.nil? && appointment_on_before_type_cast.present?

      errors.add(:appointment_on, "is not a valid date")
    end

    def corrects_attempt_not_already_corrected
      return if corrects_attempt_id.nil?
      return unless self.class.unscoped.where(corrects_attempt_id: corrects_attempt_id).where.not(id: id).exists?

      errors.add(:corrects_attempt, "has already been corrected")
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
