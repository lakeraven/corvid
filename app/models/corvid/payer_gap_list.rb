# frozen_string_literal: true

require "active_record/connection_adapters/postgresql_adapter"

module Corvid
  class PayerGapList < Corvid::ApplicationRecord
    self.table_name = "corvid_payer_gap_lists"
    include TenantScoped
    include PayerGapIdentifiers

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

    def self.calendar_date(value)
      return value if value.instance_of?(::Date) && value.start == ::Date::ITALY && value.day_fraction.zero?
      return unless ascii_text?(value) && ISO_DATE.match?(value)
      ::Date.iso8601(value)
    rescue ::Date::Error, ::ArgumentError
      nil
    end

    private

    def list_shapes
      check_tenant_and_facility
      errors.add(:payer_identifier, :invalid) unless self.class.identifier?(raw(:payer_identifier))
      errors.add(:source_kind, :invalid) unless self.class.ascii_text?(raw(:source_kind)) && SOURCE_KIND.match?(raw(:source_kind).to_s)
      errors.add(:source_version, :invalid) unless self.class.identifier?(raw(:source_version))
      %i[period_start_on period_end_on].each { |attr| check_date(attr) }
      check_period_order
      check_received_at
    end

    def check_date(attr)
      return if raw(attr).nil? || (self.class.calendar_date(raw(attr)) && public_send(attr).is_a?(::Date))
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
      errors.add(:received_at, "cannot be more than five minutes in the future") if received_at > 5.minutes.from_now
    end
  end
end
