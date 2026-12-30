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
  # Inputs fail closed: an attempted_at that is not an ISO-8601 timestamp
  # with a zone (Z or +hh:mm) or a Time, that lies in the future beyond clock
  # skew or before ATTEMPTED_AT_FLOOR (2000-01-01), an appointment date that
  # is not an ISO-8601 date, or a value that is not a date or time at all, is
  # refused as a validation error rather than stored as a guess or a blank.
  # A zoned attempted_at is stored in UTC.
  #
  # Recording an attempt never changes the referral's status or fulfilment,
  # and no attempt row means no attempt is known, never a default outcome.
  class ReferralContactAttempt < Corvid::ApplicationRecord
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

    # The only string form accepted for attempted_at: date, T, time with
    # optional fractional seconds, then Z or an explicit offset. A bare date
    # or a zone-less time would be read in the server's zone, a guess about
    # when the attempt happened; locale forms are ambiguous; and "infinity"
    # casts to a Float that is not a moment at all. Time fields and the
    # offset are range-checked here because the cast does not refuse them:
    # it drops an out-of-range offset and stores the wall time as UTC.
    ZONED_ISO_TIME = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})
      T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?
      (?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/x

    # Non-string values attempted_at may be assigned. A Date is refused: it
    # carries no time of day, so midnight in some zone would be a guess.
    TIME_TYPES = [ ::Time, ::ActiveSupport::TimeWithZone, ::DateTime ].freeze

    # Raw values appointment_on may be assigned. Anything else
    # (an Integer, a boolean) does not cast to a date and is refused.
    TEMPORAL_TYPES = [ ::Date, ::Time, ::DateTime, ::ActiveSupport::TimeWithZone, ::String ].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    belongs_to :corrects_attempt, class_name: "Corvid::ReferralContactAttempt", optional: true

    validates :channel, inclusion: { in: CHANNELS }
    validates :outcome, inclusion: { in: OUTCOMES }
    validates :attempted_at, presence: true
    validates :confirmed_by_identifier, presence: true
    validate :prc_referral_in_same_tenant
    validate :attempted_at_zoned_time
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

    def attempted_at_time?
      attempted_at.is_a?(::Time) || attempted_at.is_a?(::ActiveSupport::TimeWithZone)
    end

    # nil is left to the presence check. A String must be a zoned ISO-8601
    # timestamp that casts to a time; any other raw value must already be a
    # time. Anything else (a Date, an Integer, a locale string) would be
    # cast by guessing, or pass through and fail later in a comparison or
    # the database.
    def attempted_at_zoned_time
      raw = attempted_at_before_type_cast
      return if raw.nil?

      valid =
        if raw.is_a?(::String)
          zoned_iso_time?(raw) && attempted_at_time?
        else
          TIME_TYPES.any? { |type| raw.is_a?(type) } && attempted_at_time?
        end
      errors.add(:attempted_at, "is not a valid time") unless valid
    end

    # The cast rolls an impossible date (30 February) forward to a real
    # one, so the calendar date is checked before the cast is trusted.
    def zoned_iso_time?(raw)
      match = ZONED_ISO_TIME.match(raw)
      !match.nil? && ::Date.valid_civil?(match[:year].to_i, match[:month].to_i, match[:day].to_i)
    end

    # A cast value that is not a time (a Float infinity) cannot be placed in
    # range, so it is refused here too rather than let through unchecked.
    def attempted_at_in_plausible_range
      return if attempted_at.nil?

      unless attempted_at_time?
        errors.add(:attempted_at, "is not a valid time") unless errors.added?(:attempted_at, "is not a valid time")
        return
      end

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
