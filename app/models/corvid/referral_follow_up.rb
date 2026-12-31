# frozen_string_literal: true

require "active_record/connection_adapters/postgresql_adapter"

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
  # validity) and every String column check also holds for the value that
  # would be saved, so mutating a String after it has been read cannot
  # slip an earlier value past validation. contacted_on and
  # appointment_on accept only a Date or an ISO-8601 date String;
  # contacted_on may not be after tomorrow. barrier_codes, when unset,
  # stays empty; an assigned nil, non-Array, non-String, unknown,
  # duplicate, or in-place mutated list is refused. A blank or missing
  # confirmer is refused. facility_identifier is optional; when omitted or
  # nil it never blocks a follow-up. When given it must be a String identifier
  # equal to the referral's facility. A given facility on a referral with
  # no usable facility is reported as could not be determined; two
  # well-formed facilities that differ do not match. Invalid UTF-8 is
  # refused and never raises.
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

    # The adapter's date type, except that a String with invalid encoding
    # casts to nil. The adapter's cast runs a regexp on a String, and
    # Active Record reads the cast outside validation (when a failed save
    # rolls back), so such a String must not reach it. The raw value stays,
    # so validation still refuses it.
    class DateType < ::ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Date
      def cast_value(value)
        return if value.is_a?(::String) && !value.valid_encoding?

        super
      end
    end

    attribute :contacted_on, DateType.new
    attribute :appointment_on, DateType.new

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    validates :contacted_on, presence: true
    validate :channel_and_outcome_listed
    validate :contacted_on_iso_date
    validate :contacted_on_not_after_tomorrow
    validate :appointment_on_parseable
    validate :barrier_codes_listed
    validate :barrier_note_token_well_formed
    validate :confirmer_well_formed
    validate :facility_matches_referral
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

    # TenantScoped's presence check calls String#blank?, which raises on invalid
    # UTF-8; report such a tenant as blank here instead.
    def read_attribute_for_validation(attr)
      value = super
      return nil if attr.to_sym == :tenant_identifier && value.is_a?(::String) && !value.valid_encoding?

      value
    end

    private

    def raw(attr) = read_attribute_before_type_cast(attr)

    # Checked on the raw value so a Symbol is not cast into the list, and
    # on the saved value so a mutation after read is refused.
    def channel_and_outcome_listed
      { channel: CHANNELS, outcome: OUTCOMES }.each do |attr, list|
        errors.add(attr, :inclusion) unless list.include?(raw(attr)) && list.include?(self[attr])
      end
    end

    def iso_date_string?(value)
      return false unless value.is_a?(::String) && value.valid_encoding? && ISO_DATE.match?(value)

      ::Date.iso8601(value)
      true
    rescue ::Date::Error, ::ArgumentError
      false
    end

    def date_input?(value)
      value.instance_of?(::Date) || iso_date_string?(value)
    end

    # nil is left to the presence check. Only a Date or an ISO-8601 date
    # String that casts is accepted.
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

    # nil means no appointment. Only a Date or an ISO-8601 date String is
    # accepted; garbage is refused rather than stored as if none were given.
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
      raw_value = raw(:barrier_note_token)
      saved = barrier_note_token
      return if raw_value.nil? && saved.nil?
      return if self.class.vault_token?(raw_value) && self.class.vault_token?(saved)

      errors.add(:barrier_note_token, "must be a vault token")
    end

    def confirmer_well_formed
      identifier_required(:confirmed_by_identifier, raw(:confirmed_by_identifier))
      identifier_required(:confirmed_by_identifier, confirmed_by_identifier)
    end

    # Optional. nil on both the raw and saved value means no facility was
    # given, whether it was omitted or assigned nil. When given, the raw
    # and saved values must both be identifiers equal to the referral's
    # facility. A missing referral facility never matches a given value.
    def facility_matches_referral
      raw_value = raw(:facility_identifier)
      saved = facility_identifier
      return if raw_value.nil? && saved.nil?

      identifier_required(:facility_identifier, raw_value)
      identifier_required(:facility_identifier, saved)

      expected = prc_referral&.facility_identifier
      unless self.class.identifier?(expected)
        return errors.add(:facility_identifier, :referral_facility_undetermined,
                          message: "could not be determined: the referral has no usable facility")
      end
      return unless [ raw_value, saved ].any? { |value| self.class.identifier?(value) && value != expected }

      errors.add(:facility_identifier, :referral_facility_mismatch,
                 message: "does not match the referral's facility")
    end

    def identifier_required(attr, value)
      if !value.is_a?(::String) || (value.valid_encoding? && value.strip.empty?)
        errors.add(attr, :blank)
      elsif !self.class.identifier?(value)
        errors.add(attr, :invalid)
      end
    end

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end
  end
end
