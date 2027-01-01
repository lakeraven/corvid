# frozen_string_literal: true

require "active_record/connection_adapters/postgresql_adapter"

module Corvid
  # Tenant-scoped census row per stay (corvid#1163). Tokens only. Inputs
  # fail closed: raw and saved values are both checked; a non-String or
  # invalid encoding is refused and never raises. Dates are a Date whose
  # start is Date::ITALY or Date::GREGORIAN with no fractional day, or
  # ISO-8601, from 1900-01-01 through tomorrow. Julian and fractional
  # Dates are refused. tenant_identifier needs presence (TenantScoped)
  # and valid encoding only.
  class CensusEntry < Corvid::ApplicationRecord
    self.table_name = "corvid_census_entries"
    include TenantScoped

    ROLES = %w[attending consulting].freeze
    IDENTIFIER = /\A[A-Za-z0-9._-]{1,64}\z/
    VAULT_TOKEN = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/
    PROVIDER_TOKEN = /\A[a-z]{2,4}[_-][A-Za-z0-9_-]{1,128}\z/
    TEN_DIGIT_PROVIDER = /\A[a-z]{2,4}[_-]\d{10}\z/
    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/
    DATE_FLOOR = ::Date.new(1900, 1, 1)
    QUERY_DATE_CEILING = ::Date.new(9999, 12, 31)

    class DateType < ::ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Date
      def cast_value(value)
        return if value.is_a?(::String) && !CensusEntry.ascii_text?(value)

        super
      end
    end

    attribute :admitted_on, DateType.new
    attribute :discharged_on, DateType.new

    validate :shapes_well_formed
    validate :dates_well_formed

    class << self
      def matches?(pattern, value) = ascii_text?(value) && pattern.match?(value)
      def ascii_text?(value) = value.is_a?(::String) && value.encoding.ascii_compatible? && value.valid_encoding?
      def identifier?(value) = matches?(IDENTIFIER, value)
      def stay_identifier?(value) = identifier?(value) && value.match?(/[A-Za-z]/)
      def vault_token?(value) = matches?(VAULT_TOKEN, value)

      def provider_token?(value)
        matches?(PROVIDER_TOKEN, value) && value.match?(/\d/) && !value.match?(TEN_DIGIT_PROVIDER)
      end

      def date_input?(value) = !coerce_date(value).nil?

      def date_in_range?(value, from, to)
        date = coerce_date(value)
        !date.nil? && date >= from && date <= to
      end

      def event_date?(value) = date_in_range?(value, DATE_FLOOR, ::Date.current.next_day)
      def query_date?(value) = date_in_range?(value, DATE_FLOOR, QUERY_DATE_CEILING)

      # A Date whose start is Date::ITALY or Date::GREGORIAN with no
      # fractional day, or a real ISO calendar date. Julian and
      # fractional Dates are refused. Stored rows come back from the
      # database as proleptic Gregorian.
      def coerce_date(value)
        return value if calendar_day?(value)

        ::Date.iso8601(value) if iso_date_string?(value)
      end

      def calendar_day?(value)
        value.instance_of?(::Date) &&
          (value.start == ::Date::ITALY || value.start == ::Date::GREGORIAN) &&
          value.day_fraction.zero?
      end

      def iso_date_string?(value)
        return false unless ascii_text?(value) && ISO_DATE.match?(value)

        ::Date.iso8601(value)
        true
      rescue ::Date::Error, ::ArgumentError
        false
      end
    end

    def read_attribute_for_validation(attr)
      value = super
      bad_tenant = attr.to_sym == :tenant_identifier && value.is_a?(::String) && !self.class.ascii_text?(value)
      bad_tenant ? nil : value
    end
    private

    def raw(attr) = read_attribute_before_type_cast(attr)

    def shapes_well_formed
      errors.add(:role, :inclusion) unless ROLES.include?(raw(:role)) && ROLES.include?(role)
      identifier_pair(:facility_identifier)
      identifier_pair(:stay_identifier, :stay_identifier?)
      optional_pair(:unit, :identifier?)
      required_pair(:provider_token, :provider_token?)
      required_pair(:patient_token, :vault_token?)
      optional_pair(:coverage_token, :vault_token?)
    end

    def dates_well_formed
      date_field(:admitted_on, required: true)
      date_field(:discharged_on, required: false)
      return unless admitted_on.is_a?(::Date) && discharged_on.is_a?(::Date)
      return if discharged_on >= admitted_on

      errors.add(:discharged_on, "cannot be before admitted_on")
    end

    def identifier_pair(attr, predicate = :identifier?)
      [ raw(attr), self[attr] ].each { |value| check_identifier(attr, value, predicate) }
    end

    def check_identifier(attr, value, predicate)
      if !value.is_a?(::String) || (self.class.ascii_text?(value) && value.strip.empty?)
        errors.add(attr, :blank)
      elsif !self.class.public_send(predicate, value)
        errors.add(attr, :invalid)
      end
    end

    def required_pair(attr, predicate)
      ok = self.class.public_send(predicate, raw(attr)) && self.class.public_send(predicate, self[attr])
      errors.add(attr, :invalid) unless ok
    end

    def optional_pair(attr, predicate)
      return if raw(attr).nil? && self[attr].nil?

      required_pair(attr, predicate)
    end

    def date_field(attr, required:)
      value = raw(attr)
      return if !required && value.nil? && self[attr].nil?
      return errors.add(attr, :blank) if required && value.nil?
      return if self.class.event_date?(value) && self[attr].is_a?(::Date)

      errors.add(attr, "is not a valid date")
    end
  end
end
