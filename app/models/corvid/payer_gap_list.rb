# frozen_string_literal: true

require "active_record/connection_adapters/postgresql_adapter"

module Corvid
  class PayerGapList < Corvid::ApplicationRecord
    self.table_name = "corvid_payer_gap_lists"
    include TenantScoped

    IDENTIFIER = /\A[A-Za-z0-9._-]{1,64}\z/
    SOURCE_KIND = /\A[a-z][a-z0-9_]{0,63}\z/
    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/

    class DateType < ::ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Date
      def cast_value(value)
        return if value.is_a?(::String) && !PayerGapList.ascii_text?(value)

        super
      end
    end
    attribute :period_start_on, DateType.new
    attribute :period_end_on, DateType.new

    has_many :gaps, class_name: "Corvid::PayerGap", foreign_key: :payer_gap_list_id, inverse_of: :list

    validates :payer_identifier, :period_start_on, :period_end_on, :received_at,
              :source_kind, :source_version, presence: true
    validate :list_shapes
    before_validation :require_present_tenant
    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    def self.ascii_text?(value)
      value.is_a?(::String) && value.encoding.ascii_compatible? && value.valid_encoding?
    end

    def self.identifier?(value) = ascii_text?(value) && IDENTIFIER.match?(value)

    def self.calendar_date(value)
      return value if value.instance_of?(::Date)
      return unless ascii_text?(value) && ISO_DATE.match?(value)

      ::Date.iso8601(value)
    rescue ::Date::Error, ::ArgumentError
      nil
    end

    def read_attribute_for_validation(attr)
      value = super
      return nil if attr.to_sym == :tenant_identifier && value.is_a?(::String) && !self.class.ascii_text?(value)

      value
    end

    private

    def raw(attr) = read_attribute_before_type_cast(attr)

    def require_present_tenant
      tenant = TenantContext.current_tenant_identifier || tenant_identifier
      return if tenant.is_a?(::String) && self.class.ascii_text?(tenant) && !tenant.strip.empty?

      raise MissingTenantContextError, "current_tenant_identifier not set"
    end

    def list_shapes
      errors.add(:tenant_identifier, :invalid) unless self.class.identifier?(raw(:tenant_identifier) || tenant_identifier)
      errors.add(:tenant_identifier, :invalid) if tenant_identifier != TenantContext.current_tenant_identifier
      facility = raw(:facility_identifier)
      errors.add(:facility_identifier, :invalid) if facility && !self.class.identifier?(facility)
      errors.add(:payer_identifier, :invalid) unless self.class.identifier?(raw(:payer_identifier))
      errors.add(:source_kind, :invalid) unless self.class.ascii_text?(raw(:source_kind)) && SOURCE_KIND.match?(raw(:source_kind).to_s)
      errors.add(:source_version, :invalid) unless self.class.identifier?(raw(:source_version))
      %i[period_start_on period_end_on].each { |attr| check_date(attr) }
      check_period_order
      check_received_at
    end

    def check_date(attr)
      value = raw(attr)
      return if value.nil? || (self.class.calendar_date(value) && public_send(attr).is_a?(::Date))

      errors.add(attr, "is not a valid date")
    end

    def check_period_order
      start_on = self.class.calendar_date(raw(:period_start_on))
      end_on = self.class.calendar_date(raw(:period_end_on))
      return if start_on.nil? || end_on.nil? || end_on >= start_on

      errors.add(:period_end_on, "must be on or after period_start_on")
    end

    def check_received_at
      value = raw(:received_at)
      return if value.nil?
      timed = value.is_a?(::Time) || value.is_a?(::DateTime) || value.is_a?(::ActiveSupport::TimeWithZone)
      return errors.add(:received_at, "is not a valid time") unless timed && received_at.respond_to?(:<=)
      return if received_at <= 5.minutes.from_now

      errors.add(:received_at, "cannot be more than five minutes in the future")
    end
  end
end
