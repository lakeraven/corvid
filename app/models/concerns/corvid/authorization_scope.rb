# frozen_string_literal: true

module Corvid
  # Bounds of an approved PRC authorization (#211): inclusive dates, approved
  # units, and a dollar cap in integer cents, plus how much of each has been
  # drawn. A null date, unit count, or amount is undetermined. It grants no
  # remaining balance and accepts no draw against that bound.
  #
  # record_authorized_usage! checks its arguments before taking a lock. Inside
  # the lock it re-reads the row and refuses, without writing, unless status,
  # validity, units, and amount all still cover the draw. Units and cents in
  # one call are kept together: a refused amount does not consume units.
  module AuthorizationScope
    extend ActiveSupport::Concern

    AUTHORIZATION_TYPES = %w[prospective concurrent retrospective].freeze

    # Raised when a draw is refused. #reason is the first failing check.
    class AuthorizationUsageRefused < StandardError
      attr_reader :reason

      def initialize(reason)
        @reason = reason
        super(reason.to_s)
      end
    end

    included do
      unless const_defined?(:AUTHORIZATION_TYPES, false)
        const_set(:AUTHORIZATION_TYPES, AUTHORIZATION_TYPES)
      end
      unless const_defined?(:AuthorizationUsageRefused, false)
        const_set(:AuthorizationUsageRefused, AuthorizationUsageRefused)
      end

      monetize :authorized_amount_cents, with_model_currency: :currency_iso, allow_nil: true
      # allow_nil: the column is NOT NULL, but money-rails treats 0 cents as
      # blank. Zero is a recorded amount (nothing drawn yet), so it must validate.
      monetize :used_amount_cents, with_model_currency: :currency_iso, allow_nil: true

      # money-rails' generated reader returns nil for 0 cents. Build Money from
      # the integer cents so zero stays zero and nil stays "not recorded".
      define_method(:authorized_amount) do
        cents = authorized_amount_cents
        cents.nil? ? nil : Money.from_cents(cents, currency_iso)
      end
      define_method(:used_amount) do
        cents = used_amount_cents
        cents.nil? ? nil : Money.from_cents(cents, currency_iso)
      end

      validates :authorized_units,
                numericality: { only_integer: true, greater_than_or_equal_to: 0 },
                allow_nil: true
      validates :authorization_type, inclusion: { in: AUTHORIZATION_TYPES }, allow_nil: true
      validate :authorization_dates_parseable
      validate :authorization_dates_in_order
      validate :authorized_amount_not_negative
      validate :used_counters_within_authorized
    end

    def remaining_units
      return if authorized_units.nil?

      authorized_units - used_units
    end

    def remaining_amount
      cents = remaining_amount_cents
      return if cents.nil?

      Money.from_cents(cents, currency_iso)
    end

    def days_until_expiration(on = Date.current)
      return if authorized_through.nil?

      authorized_through.jd - on.jd
    end

    def expired?(on = Date.current)
      !authorized_through.nil? && authorized_through < on
    end

    def units_exhausted?
      !authorized_units.nil? && !used_units.nil? && used_units >= authorized_units
    end

    def authorization_validity(on = Date.current)
      return :undetermined if authorized_from.nil? || authorized_through.nil?
      return :expired if on > authorized_through
      return :not_yet_valid if on < authorized_from

      :valid
    end

    def record_authorized_usage!(units: 0, amount: nil, on: Date.current)
      validate_usage_arguments!(units, amount)
      with_lock { apply_authorized_usage!(units, amount, on) }
    end

    private

    # A present raw value that casts to nil would otherwise be stored as "no
    # date", which is undetermined, not a rejected input.
    def authorization_dates_parseable
      %i[authorized_from authorized_through].each do |name|
        raw = public_send(:"#{name}_before_type_cast")
        next unless raw.present? && public_send(name).nil?

        errors.add(name, "is not a date")
      end
    end

    def authorization_dates_in_order
      return if authorized_from.nil? || authorized_through.nil?
      return unless authorized_from > authorized_through

      errors.add(:authorized_from, "is after authorized_through")
    end

    def authorized_amount_not_negative
      return if authorized_amount_cents.nil? || authorized_amount_cents >= 0

      errors.add(:authorized_amount, "must be greater than or equal to 0")
    end

    def used_counters_within_authorized
      bounded_counter(:used_units, used_units, authorized_units)
      bounded_counter(:used_amount, used_amount_cents, authorized_amount_cents)
    end

    def bounded_counter(error_key, used, authorized)
      return if used.nil? || used <= 0

      if authorized.nil?
        errors.add(error_key, "cannot be recorded without an authorized value")
      elsif used > authorized
        errors.add(error_key, "exceeds the authorized value")
      end
    end

    def validate_usage_arguments!(units, amount)
      raise ArgumentError, "units must be an Integer" unless units.is_a?(Integer)
      raise ArgumentError, "units must not be negative" if units.negative?

      validate_usage_amount!(amount)
      return if units.positive? || drawable_cents(amount).positive?

      raise ArgumentError, "nothing to record"
    end

    def validate_usage_amount!(amount)
      return if amount.nil?

      raise ArgumentError, "amount must be Money" unless amount.is_a?(Money)
      raise ArgumentError, "amount must be whole cents" unless amount.cents.is_a?(Integer)
      raise ArgumentError, "amount currency must match the referral" unless amount_currency_matches?(amount)
      raise ArgumentError, "amount must not be negative" if amount.cents.negative?
    end

    def amount_currency_matches?(amount)
      amount.currency.iso_code == currency_iso
    end

    # Whole cents to add. Callers have already rejected a non-Money, a
    # fractional, a negative, or a mismatched currency. Nil and zero add nothing.
    def drawable_cents(amount)
      return 0 if amount.nil?

      amount.cents
    end

    # Argument checks have already run. with_lock reloaded this row, so the
    # counters below are the locked database values. The first failure wins,
    # and the counters are left unchanged.
    def apply_authorized_usage!(units, amount, on)
      cents = drawable_cents(amount)
      reason = authorized_usage_refusal(units, cents, on)
      raise AuthorizationUsageRefused.new(reason) if reason

      self.used_units = used_units + units
      self.used_amount_cents = used_amount_cents + cents
      save!
      self
    end

    def authorized_usage_refusal(units, cents, on)
      return :not_authorized unless status.to_s == "authorized"

      usage_validity_reason(on) || units_refusal(units) || amount_refusal(cents)
    end

    def usage_validity_reason(on)
      case authorization_validity(on)
      when :undetermined then :validity_undetermined
      when :expired then :expired
      when :not_yet_valid then :not_yet_valid
      end
    end

    def units_refusal(units)
      return if units <= 0
      return :units_undetermined if authorized_units.nil?
      return :insufficient_units if units > remaining_units

      nil
    end

    def amount_refusal(cents)
      return if cents <= 0
      return :amount_undetermined if authorized_amount_cents.nil?

      :insufficient_amount if cents > remaining_amount_cents
    end

    def remaining_amount_cents
      return if authorized_amount_cents.nil?

      authorized_amount_cents - used_amount_cents
    end
  end
end
