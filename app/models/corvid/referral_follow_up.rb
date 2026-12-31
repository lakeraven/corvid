# frozen_string_literal: true

require "active_record/connection_adapters/postgresql_adapter"

module Corvid
  # Staff follow-up on a PRC referral (corvid#1202): contacted_on, channel,
  # outcome, optional appointment and barrier codes, confirming staff
  # identifier. Barrier notes are vault tokens only. Append-only. Recording
  # one changes nothing on the referral: no status, touch, or fulfilment.
  #
  # Inputs fail closed. A value is checked as given and as it would be
  # saved, so a String mutated after it was read cannot pass. A non-String,
  # locale date, Integer or boolean is refused, never cast into validity.
  # A String must be valid and ASCII-compatible before any regexp runs on
  # it; any other encoding is refused and never raises. Dates accept only
  # a Date or an ISO-8601 date String; contacted_on may not be after
  # tomorrow. barrier_codes, when unset, stays empty; nil, unknown or
  # duplicate entries are refused. A blank confirmer is refused.
  # facility_identifier is optional and never blocks a follow-up when
  # omitted; when given it must match the referral's persisted facility.
  # Tenant must be a String matching the referral's persisted tenant. A
  # missing referral facility is could not be determined, never a match.
  class ReferralFollowUp < Corvid::ApplicationRecord
    self.table_name = "corvid_referral_follow_ups"

    include TenantScoped

    # Same sets as the corvid_referral_follow_ups_*_check constraints (ADR 0002).
    CHANNELS = %w[staff_call outreach_app portal].freeze
    OUTCOMES = %w[reached not_reached declined].freeze
    BARRIER_CODES = %w[transport cost unaware other].freeze

    # Staff identifier: letters, digits, dot, underscore, hyphen, 1 to 64.
    IDENTIFIER = /\A[A-Za-z0-9._-]{1,64}\z/
    # Vault token (ADR 0003 §4): 2-4 lowercase letters, underscore, then
    # 1-128 letters, digits and hyphens.
    VAULT_TOKEN = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/

    # Only ISO-8601 date Strings; locale forms such as 03/17/2001 are ambiguous.
    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/

    # Adapter date type, except a String that is not valid ASCII-compatible
    # text casts to nil. The adapter cast runs a regexp, and Active Record
    # reads the cast outside validation, so such a String must not reach
    # it. The raw value stays, so validation still refuses it.
    class DateType < ::ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Date
      def cast_value(value)
        return if value.is_a?(::String) && !ReferralFollowUp.ascii_text?(value)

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
    validate :tenant_identifier_well_formed
    validate :prc_referral_in_same_tenant

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    class << self
      def matches?(pattern, value)
        ascii_text?(value) && pattern.match?(value)
      end

      def ascii_text?(value)
        value.is_a?(::String) && value.encoding.ascii_compatible? && value.valid_encoding?
      end

      def identifier?(value) = matches?(IDENTIFIER, value)
      def vault_token?(value) = matches?(VAULT_TOKEN, value)
    end

    # TenantScoped's presence check calls String#blank?, which raises on
    # invalid UTF-8; report such a tenant as blank here instead.
    def read_attribute_for_validation(attr)
      value = super
      return nil if attr.to_sym == :tenant_identifier && value.is_a?(::String) && !self.class.ascii_text?(value)

      value
    end

    private

    def raw(attr) = read_attribute_before_type_cast(attr)

    # Raw value so a Symbol is not cast into the list; saved value so a
    # mutation after read is refused.
    def channel_and_outcome_listed
      { channel: CHANNELS, outcome: OUTCOMES }.each do |attr, list|
        errors.add(attr, :inclusion) unless list.include?(raw(attr)) && list.include?(self[attr])
      end
    end

    def iso_date_string?(value)
      return false unless self.class.ascii_text?(value) && ISO_DATE.match?(value)

      ::Date.iso8601(value)
      true
    rescue ::Date::Error, ::ArgumentError
      false
    end

    def date_input?(value)
      value.instance_of?(::Date) || iso_date_string?(value)
    end

    # nil is left to the presence check.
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

    # nil means no appointment. Garbage is refused rather than stored as blank.
    def appointment_on_parseable
      value = raw(:appointment_on)
      return if value.nil?
      return if date_input?(value) && appointment_on.is_a?(::Date)

      errors.add(:appointment_on, "is not a valid date")
    end

    # Unset stays the empty default. A user-assigned value is checked as
    # given and as it would be saved, so a mutation before save is refused.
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

    def tenant_identifier_well_formed
      identifier_required(:tenant_identifier, raw(:tenant_identifier))
    end

    # Optional. nil on both raw and saved means no facility was given.
    # When given, both must be identifiers equal to the referral's
    # persisted facility. A missing referral facility never matches.
    def facility_matches_referral
      raw_value = raw(:facility_identifier)
      saved = facility_identifier
      return if raw_value.nil? && saved.nil?

      identifier_required(:facility_identifier, raw_value)
      identifier_required(:facility_identifier, saved)

      expected = prc_referral&.attribute_in_database(:facility_identifier)
      unless self.class.identifier?(expected)
        return errors.add(:facility_identifier, :referral_facility_undetermined,
                          message: "could not be determined: the referral has no usable facility")
      end
      return unless [ raw_value, saved ].any? { |value| self.class.identifier?(value) && value != expected }

      errors.add(:facility_identifier, :referral_facility_mismatch,
                 message: "does not match the referral's facility")
    end

    def identifier_required(attr, value)
      if !value.is_a?(::String) || (self.class.ascii_text?(value) && value.strip.empty?)
        errors.add(attr, :blank)
      elsif !self.class.identifier?(value)
        errors.add(attr, :invalid)
      end
    end

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier

      expected = prc_referral.attribute_in_database(:tenant_identifier)
      return if expected == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
      errors.add(:tenant_identifier, "must belong to the same tenant as the referral")
    end
  end
end
