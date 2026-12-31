# frozen_string_literal: true

module Corvid
  # One staff-recorded follow-up on a PRC referral (corvid#1202): when
  # contact was made, by which channel, the outcome, an optional
  # appointment date and barrier codes, and the confirming staff
  # identifier. Barrier notes are vault tokens only, so the table adds no
  # free-text PHI surface.
  #
  # Append-only. A recorded follow-up is never edited or deleted.
  #
  # Recording a follow-up changes nothing on the referral: no status, no
  # touch, no fulfilment report. PrcReferral has no guarded transition to
  # a scheduled state yet.
  #
  # Inputs fail closed. A value is checked as given (a non-String, a
  # locale date, an Integer or a boolean is refused, never cast into
  # validity). contacted_on must be a Date or an ISO-8601 date, not after
  # tomorrow. appointment_on, when present, must parse as an ISO-8601
  # date. barrier_codes, when unset, stays empty; an assigned nil,
  # non-Array, non-String, unknown, duplicate, or in-place mutated list
  # is refused. A blank or missing confirmer is refused.
  class ReferralFollowUp < Corvid::ApplicationRecord
    self.table_name = "corvid_referral_follow_ups"

    include TenantScoped

    # Same sets as the corvid_referral_follow_ups_*_check constraints (ADR 0002).
    CHANNELS = %w[staff_call outreach_app portal].freeze
    OUTCOMES = %w[reached not_reached declined].freeze
    BARRIER_CODES = %w[transport cost unaware other].freeze

    # A staff identifier: letters, digits, dot, underscore and hyphen, 1 to 64.
    IDENTIFIER = /\A[A-Za-z0-9._-]{1,64}\z/
    # A vault token (ADR 0003 §4): a lowercase type prefix of two to four
    # letters, an underscore, then an opaque body of 1-128 letters, digits
    # and hyphens.
    VAULT_TOKEN = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/

    # The only string form accepted for contacted_on and appointment_on.
    # Other forms, such as 03/17/2001, are ambiguous between day-first and
    # month-first readings.
    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/

    # Raw values a date column may be assigned besides an ISO String.
    DATE_TYPES = [ ::Date, ::Time, ::DateTime, ::ActiveSupport::TimeWithZone ].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    validates :contacted_on, presence: true
    validate :channel_and_outcome_listed
    validate :contacted_on_iso_date
    validate :contacted_on_not_after_tomorrow
    validate :appointment_on_parseable
    validate :barrier_codes_listed
    validate :barrier_note_token_well_formed
    validate :confirmer_well_formed
    validate :prc_referral_in_same_tenant

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    class << self
      def matches?(pattern, value)
        value.is_a?(::String) && value.valid_encoding? && pattern.match?(value)
      end

      def identifier?(value) = matches?(IDENTIFIER, value)
      def vault_token?(value) = matches?(VAULT_TOKEN, value)
    end

    private

    def raw(attr) = read_attribute_before_type_cast(attr)

    # Checked on the raw value, so a Symbol is not cast into the list.
    def channel_and_outcome_listed
      errors.add(:channel, :inclusion) unless CHANNELS.include?(raw(:channel))
      errors.add(:outcome, :inclusion) unless OUTCOMES.include?(raw(:outcome))
    end

    def iso_date_string?(value)
      return false unless value.is_a?(::String) && value.match?(ISO_DATE)

      ::Date.iso8601(value)
      true
    rescue ::Date::Error, ::ArgumentError
      false
    end

    def date_input?(value)
      return true if iso_date_string?(value)

      DATE_TYPES.any? { |type| value.is_a?(type) }
    end

    # nil is left to the presence check. A String must be an ISO-8601 date
    # that casts; any other raw value must already be a date or time.
    def contacted_on_iso_date
      value = raw(:contacted_on)
      return if value.nil?
      return if date_input?(value) && contacted_on.is_a?(::Date)

      errors.add(:contacted_on, "is not a valid date")
    end

    def contacted_on_not_after_tomorrow
      return unless contacted_on.is_a?(::Date)
      return if contacted_on <= Date.current.next_day

      errors.add(:contacted_on, "cannot be after tomorrow")
    end

    # nil means no appointment. Garbage is refused rather than stored as
    # if no appointment were given.
    def appointment_on_parseable
      value = raw(:appointment_on)
      return if value.nil?
      return if date_input?(value) && appointment_on.is_a?(::Date)

      errors.add(:appointment_on, "is not a valid date")
    end

    # Unset is the column default (empty). A user-assigned value is checked
    # as given, so a Symbol or nested Array is not cast into the list. The
    # cast value is checked too, so an in-place change before save is refused.
    def barrier_codes_listed
      raw_ok = !barrier_codes_came_from_user? || listed_barrier_codes?(raw(:barrier_codes))
      return if raw_ok && listed_barrier_codes?(barrier_codes)

      errors.add(:barrier_codes, :invalid)
    end

    def listed_barrier_codes?(value)
      value.is_a?(::Array) &&
        value.uniq.size == value.size &&
        value.all? { |code| code.is_a?(::String) && BARRIER_CODES.include?(code) }
    end

    def barrier_note_token_well_formed
      value = raw(:barrier_note_token)
      return if value.nil?

      errors.add(:barrier_note_token, "must be a vault token") unless self.class.vault_token?(value)
    end

    def confirmer_well_formed
      value = raw(:confirmed_by_identifier)
      if !value.is_a?(::String) || (value.valid_encoding? && value.strip.empty?)
        errors.add(:confirmed_by_identifier, :blank)
      elsif !self.class.identifier?(value)
        errors.add(:confirmed_by_identifier, :invalid)
      end
    end

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end
  end
end
