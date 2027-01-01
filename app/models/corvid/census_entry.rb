# frozen_string_literal: true

require "active_record/connection_adapters/postgresql_adapter"

module Corvid
  # Tenant-scoped census row per stay (corvid#1163). Tokens only. Inputs
  # fail closed: raw and saved values are both checked; a non-String or
  # invalid encoding is refused and never raises. Dates are Date or ISO-8601.
  class CensusEntry < Corvid::ApplicationRecord
    self.table_name = "corvid_census_entries"
    include TenantScoped

    ROLES = %w[attending consulting].freeze
    IDENTIFIER = /\A[A-Za-z0-9._-]{1,64}\z/
    VAULT_TOKEN = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/
    PROVIDER_TOKEN = /\A[a-z]{2,4}[_-][A-Za-z0-9_-]{1,128}\z/
    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/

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
      def vault_token?(value) = matches?(VAULT_TOKEN, value)
      def provider_token?(value) = matches?(PROVIDER_TOKEN, value) && value.match?(/\d/)
      def date_input?(value) = value.instance_of?(::Date) || iso_date_string?(value)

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
      %i[tenant_identifier facility_identifier stay_identifier].each { |attr| identifier_pair(attr) }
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

    def identifier_pair(attr)
      [ raw(attr), self[attr] ].each { |value| check_identifier(attr, value) }
    end

    def check_identifier(attr, value)
      if !value.is_a?(::String) || (self.class.ascii_text?(value) && value.strip.empty?)
        errors.add(attr, :blank)
      elsif !self.class.identifier?(value)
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
      return if self.class.date_input?(value) && self[attr].is_a?(::Date)

      errors.add(attr, "is not a valid date")
    end
  end
end
