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
  # Inputs fail closed: an attempt dated in the future beyond clock skew or
  # before ATTEMPTED_AT_FLOOR, an appointment date that is not an ISO-8601
  # date, or a value that is not a date or time at all, is refused as a
  # validation error rather than stored as a guess or a blank.
  #
  # Recording an attempt never changes the referral's status or fulfilment,
  # and no attempt row means no attempt is known, never a default outcome.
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

    # The earliest attempted_at accepted. Referral contact attempts recorded
    # in this system postdate it, so an earlier value is a mistyped or
    # mis-parsed date (such as a two-digit year), not an attempt.
    ATTEMPTED_AT_FLOOR = Time.utc(2000, 1, 1).freeze

    # The only string form accepted for appointment_on. Other forms, such as
    # 03/04/2026, are ambiguous between day-first and month-first readings.
    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/

    # Raw values a date or time attribute may be assigned. Anything else
    # (an Integer, a boolean) does not cast to a date and is refused.
    TEMPORAL_TYPES = [ ::Date, ::Time, ::DateTime, ::ActiveSupport::TimeWithZone, ::String ].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    belongs_to :corrects_attempt, class_name: "Corvid::ReferralContactAttempt", optional: true

    validates :channel, inclusion: { in: CHANNELS }
    validates :outcome, inclusion: { in: OUTCOMES }
    validates :attempted_at, presence: true
    validates :confirmed_by_identifier, presence: true
    validate :prc_referral_in_same_tenant
    validate :attempted_at_temporal
    validate :attempted_at_in_plausible_range
    validate :appointment_on_parseable
    validate :corrects_attempt_on_same_referral
    validate :corrects_attempt_not_already_corrected

    # id breaks ties on attempted_at, so the later-recorded attempt is the
    # latest when two share a time.
    scope :chronological, -> { order(attempted_at: :asc, id: :asc) }
    scope :reverse_chronological, -> { order(attempted_at: :desc, id: :desc) }

    # Attempts no other attempt corrects. Within a referral this is the
    # attempts that still stand; a corrected attempt is superseded by its
    # correction. The subquery goes through the tenant default scope like the
    # outer query. It is filtered to non-null so NOT IN never meets a NULL
    # and silently matches nothing.
    scope :not_superseded, lambda {
      where.not(id: ReferralContactAttempt.where.not(corrects_attempt_id: nil).select(:corrects_attempt_id))
    }

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    private

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end

    def temporal_input?(raw)
      raw.nil? || TEMPORAL_TYPES.any? { |type| raw.is_a?(type) }
    end

    # A raw value that is not a date or time (an Integer, a boolean) would
    # otherwise pass through the cast unchanged and fail later in a
    # comparison or the database.
    def attempted_at_temporal
      return if temporal_input?(attempted_at_before_type_cast)

      errors.add(:attempted_at, "is not a valid time")
    end

    def attempted_at_in_plausible_range
      return unless attempted_at.is_a?(::Time) || attempted_at.is_a?(::ActiveSupport::TimeWithZone)

      if attempted_at > Time.current + FUTURE_TOLERANCE
        errors.add(:attempted_at, "cannot be in the future")
      elsif attempted_at < ATTEMPTED_AT_FLOOR
        errors.add(:attempted_at, "is too early to be a contact attempt")
      end
    end

    # nil means no appointment. A String must be an ISO-8601 date that
    # parses; any other raw value must already be a date or time. A value
    # that does not cast is refused rather than stored as if no appointment
    # were given.
    def appointment_on_parseable
      raw = appointment_on_before_type_cast
      return if raw.nil?

      valid =
        if raw.is_a?(::String)
          raw.match?(ISO_DATE) && appointment_on.is_a?(::Date)
        else
          temporal_input?(raw) && appointment_on.is_a?(::Date)
        end
      errors.add(:appointment_on, "is not a valid date") unless valid
    end

    # Runs only once the tenant-scoped corrects_attempt resolved to an
    # attempt on this referral, so the error never reveals whether an id
    # from another tenant exists or has been corrected. The database unique
    # index on corrects_attempt_id still refuses a concurrent duplicate.
    def corrects_attempt_not_already_corrected
      return unless corrects_attempt_on_this_referral?
      return unless self.class.where(corrects_attempt_id: corrects_attempt_id).where.not(id: id).exists?

      errors.add(:corrects_attempt, "has already been corrected")
    end

    # The corrected attempt is loaded through the tenant default scope, so an
    # id from another tenant resolves to nothing and is refused here with the
    # same error as an id that does not exist.
    def corrects_attempt_on_same_referral
      return if corrects_attempt_id.nil? && corrects_attempt.nil?
      return if corrects_attempt_on_this_referral?

      errors.add(:corrects_attempt, "must be an attempt on the same referral")
    end

    def corrects_attempt_on_this_referral?
      target = corrects_attempt
      !target.nil? && target.tenant_identifier == tenant_identifier && target.prc_referral_id == prc_referral_id
    end
  end
end
