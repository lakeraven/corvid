# frozen_string_literal: true

module Corvid
  module Billing
    # Immutable answer from a clearinghouse status poll.
    #
    # `.found` is a usable report. Status is one of pending, accepted,
    # rejected, paid, or denied. Amounts are integer cents, zero or
    # greater, or nil. A Float, BigDecimal, String, or negative amount is
    # refused. paid_date is a Date or nil. A DateTime, Time, String, or
    # Integer is refused. `.not_found` means the identifier is unknown.
    # `.unavailable` means the poll produced no usable answer. Neither
    # sentinel is a payment or an acceptance.
    class ClaimStatusReport
      STATUSES = %w[pending accepted rejected paid denied].freeze

      attr_reader :status, :paid_amount_cents, :adjustment_amount_cents, :paid_date, :reason

      def self.found(status:, paid_amount_cents: nil, adjustment_amount_cents: nil, paid_date: nil, reason: nil)
        new(
          :found,
          status: validated_status(status),
          paid_amount_cents: validated_cents(paid_amount_cents),
          adjustment_amount_cents: validated_cents(adjustment_amount_cents),
          paid_date: validated_date(paid_date),
          reason: freeze_text(reason)
        )
      end

      def self.not_found
        new(:not_found)
      end

      def self.unavailable
        new(:unavailable)
      end

      def found?
        @disposition == :found
      end

      def not_found?
        @disposition == :not_found
      end

      def unavailable?
        @disposition == :unavailable
      end

      private

      def initialize(disposition, status: nil, paid_amount_cents: nil, adjustment_amount_cents: nil, paid_date: nil, reason: nil)
        @disposition = disposition
        @status = status
        @paid_amount_cents = paid_amount_cents
        @adjustment_amount_cents = adjustment_amount_cents
        @paid_date = paid_date
        @reason = reason
        freeze
      end

      class << self
        private

        def validated_status(status)
          raise ArgumentError, "status is blank" unless String === status
          raise ArgumentError, "status is blank" if status.strip.empty?
          raise ArgumentError, "status is not allowed" unless STATUSES.include?(status)

          status.dup.freeze
        end

        def validated_cents(amount)
          return if amount.nil?
          raise ArgumentError, "amount must be integer cents" unless Integer === amount
          raise ArgumentError, "amount must be zero or greater" if amount.negative?

          amount
        end

        def validated_date(value)
          return if value.nil?
          # DateTime subclasses Date. Module#=== ignores an override of is_a?.
          raise ArgumentError, "paid_date must be a Date" unless Date === value && !(DateTime === value)

          value
        end

        def freeze_text(value)
          return if value.nil?

          value.is_a?(String) ? value.dup.freeze : value
        end
      end
      private_class_method :new
    end
  end
end
