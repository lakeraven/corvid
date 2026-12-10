# frozen_string_literal: true

module Corvid
  # Bounds of an approved PRC authorization (#211): inclusive dates, approved
  # units, and a dollar cap in integer cents, plus how much of each has been
  # drawn. A null date, unit count, or amount is undetermined. It grants no
  # remaining balance and accepts no draw against that bound.
  #
  # record_authorized_usage! checks its arguments before taking a lock. `on`
  # has to be a Date (a Time or DateTime is a different instant, not a
  # calendar day) and the row has to already be saved. Inside the lock it
  # re-reads the row and refuses, without writing, unless status, validity,
  # units, and amount all still cover the draw. Units and cents in one call
  # are kept together: a refused amount does not consume units. If save!
  # raises, the in-memory counters go back to the values from before that
  # draw. If the transaction the draw ran in rolls back — a savepoint
  # included — those counters are re-read from the database, which still
  # holds any earlier draw the savepoint did not undo.
  module AuthorizationScope
    extend ActiveSupport::Concern

    AUTHORIZATION_TYPES = %w[prospective concurrent retrospective].freeze
    # Postgres `integer` is four signed bytes. Anything larger raises on
    # save instead of failing validation, so the model refuses it first.
    SIGNED_INTEGER_MAX = 2_147_483_647
    # Postgres `bigint` is eight signed bytes. 2**63 does not fit; reject
    # it here so valid? records an error instead of raising.
    SIGNED_BIGINT_MAX = 9_223_372_036_854_775_807
    ISO_DATE = /\A(\d{4})-(\d{2})-(\d{2})\z/
    # Optional sign and digits only. Floats, booleans, and arrays are not
    # integers, including values whose to_i would be nil or 0.
    INTEGER_DIGITS = /\A[+-]?\d+\z/
    INTEGER_COLUMNS = {
      authorized_units: { allow_nil: true, maximum: SIGNED_INTEGER_MAX }.freeze,
      used_units: { allow_nil: false }.freeze,
      authorized_amount_cents: { allow_nil: true, maximum: SIGNED_BIGINT_MAX }.freeze,
      used_amount_cents: { allow_nil: false, maximum: SIGNED_BIGINT_MAX }.freeze
    }.freeze

    # Raised when a draw is refused. #reason is the first failing check.
    class AuthorizationUsageRefused < StandardError
      attr_reader :reason

      def initialize(reason)
        @reason = reason
        super(reason.to_s)
      end
    end

    # Integer columns turn true into 1, false into 0, and call to_i, which
    # rescues Infinity, NaN, and arrays into nil. A fractional assignment
    # has to stay fractional, and any other non-integer has to stay as
    # given, so validation can reject it instead of storing nil, 0, or a
    # truncated amount. An empty string is still nil.
    class UntruncatedInteger < ActiveRecord::Type::Integer
      def cast(value)
        case value
        when nil, ::Integer
          value
        when ::String
          cast_integer_string(value)
        else
          value
        end
      end

      # Range checks compare with <=, which raises for an Array. Garbage
      # never becomes a database integer; an out-of-range Integer still does.
      def serialize(value)
        return super if value.nil? || value.is_a?(::Integer)

        value
      end

      def serialize_cast_value(value)
        return super if value.is_a?(::Integer)

        value
      end

      private

      def cast_integer_string(value)
        return if value.blank?
        return value unless value.match?(INTEGER_DIGITS)

        value.to_i
      end
    end

    # ActiveRecord turns 31 February into 3 March when it builds a Time from
    # a multiparameter hash. An impossible calendar day is not a date, so
    # the cast stays empty and validation can reject the hash.
    class AuthorizationDate < ActiveRecord::Type::Date
      def cast(value)
        return if value.is_a?(::Hash) && !civil_multiparameter_date?(value)

        super
      end

      def assert_valid_value(value)
        super unless value.is_a?(::Hash)
      end

      private

      def civil_multiparameter_date?(value)
        year, month, day = [ 1, 2, 3 ].map { |index| value[index] || value[index.to_s] }
        return false if year.nil? || month.nil? || day.nil?
        return false unless integer_part?(year) && integer_part?(month) && integer_part?(day)

        ::Date.valid_civil?(year.to_i, month.to_i, day.to_i)
      end

      def integer_part?(value)
        value.is_a?(::Integer) || (value.is_a?(::String) && value.match?(/\A-?\d+\z/))
      end
    end

    included do
      unless const_defined?(:AUTHORIZATION_TYPES, false)
        const_set(:AUTHORIZATION_TYPES, AUTHORIZATION_TYPES)
      end
      unless const_defined?(:AuthorizationUsageRefused, false)
        const_set(:AuthorizationUsageRefused, AuthorizationUsageRefused)
      end

      decorate_attributes(
        %w[authorized_units used_units authorized_amount_cents used_amount_cents]
      ) do |_name, type|
        UntruncatedInteger.new(limit: type.limit)
      end
      decorate_attributes(%w[authorized_from authorized_through]) do |_name, _type|
        AuthorizationDate.new
      end

      # money-rails numericality parses with Float and then Money.new, which
      # raises on NaN or Infinity. Reject raw cents in authorization_integers_strict
      # instead. allow_nil stays: money-rails treats 0 cents as blank, and zero
      # is a recorded amount (nothing drawn yet).
      monetize :authorized_amount_cents,
               with_model_currency: :currency_iso,
               allow_nil: true,
               numericality: false,
               subunit_numericality: false
      monetize :used_amount_cents,
               with_model_currency: :currency_iso,
               allow_nil: true,
               numericality: false,
               subunit_numericality: false

      # money-rails' generated reader returns nil for 0 cents, and Money.new
      # raises when cents are not a finite number. Integer cents only: zero
      # stays zero, nil stays "not recorded", anything else stays nil.
      define_method(:authorized_amount) do
        cents = authorized_amount_cents
        cents.is_a?(::Integer) ? Money.from_cents(cents, currency_iso) : nil
      end
      define_method(:used_amount) do
        cents = used_amount_cents
        cents.is_a?(::Integer) ? Money.from_cents(cents, currency_iso) : nil
      end

      validate :authorization_integers_strict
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
      require_usage_date!(on)
      return if authorized_through.nil?

      authorized_through.jd - on.jd
    end

    def expired?(on = Date.current)
      require_usage_date!(on)
      !authorized_through.nil? && authorized_through < on
    end

    def units_exhausted?
      !authorized_units.nil? && !used_units.nil? && used_units >= authorized_units
    end

    def authorization_validity(on = Date.current)
      require_usage_date!(on)
      return :undetermined if authorized_from.nil? || authorized_through.nil?
      return :expired if on > authorized_through
      return :not_yet_valid if on < authorized_from

      :valid
    end

    def record_authorized_usage!(units: 0, amount: nil, on: Date.current)
      validate_usage_arguments!(units, amount, on)
      with_lock { apply_authorized_usage!(units, amount, on) }
    end

    private

    # A Date, or a real ISO calendar day in years 1 through 9999. Anything
    # else (a locale string, an Integer, a boolean, an impossible
    # multiparameter hash, a date the YYYY-MM-DD pattern cannot express)
    # must not become a silent nil or a rolled-over day. Comparison waits
    # until both sides are Dates, so a failed cast cannot raise out of valid?.
    def authorization_dates_parseable
      %i[authorized_from authorized_through].each do |name|
        raw = public_send(:"#{name}_before_type_cast")
        next if authorization_date_accepted?(raw, public_send(name))

        errors.add(name, "is not a date")
      end
    end

    def authorization_date_accepted?(raw, cast)
      return true if raw.nil? || blank_date_string?(raw, cast)
      return iso_expressible_date?(raw, cast) if raw.instance_of?(::Date) && cast.instance_of?(::Date)
      return iso_calendar_date?(raw, cast) if raw.is_a?(::String)
      return multiparameter_calendar_date?(raw, cast) if raw.is_a?(::Hash)

      false
    end

    # Year 10000 formats with more than four digits, so it cannot match
    # ISO_DATE. Year 0 formats as 0000, which the pattern allows and the
    # 1..9999 bound rejects.
    def iso_expressible_date?(raw, cast)
      formatted = format("%04d-%02d-%02d", raw.year, raw.month, raw.day)
      iso_calendar_date?(formatted, cast) && raw == cast
    end

    def blank_date_string?(raw, cast)
      raw.is_a?(::String) && raw.blank? && cast.nil?
    end

    def iso_calendar_date?(raw, cast)
      match = ISO_DATE.match(raw)
      return false unless match

      year, month, day = match.captures.map(&:to_i)
      calendar_date?(year, month, day, cast)
    end

    def multiparameter_calendar_date?(raw, cast)
      parts = [ 1, 2, 3 ].map { |index| raw[index] || raw[index.to_s] }
      return false unless parts.all? { |part| part.is_a?(::Integer) || part.is_a?(::String) }

      year, month, day = parts.map(&:to_i)
      calendar_date?(year, month, day, cast)
    end

    def calendar_date?(year, month, day, cast)
      return false unless year.between?(1, 9999)
      return false unless ::Date.valid_civil?(year, month, day)
      return false unless cast.instance_of?(::Date)

      cast == ::Date.new(year, month, day)
    end

    # Integer or a string of an optional sign plus digits. Empty string on
    # an allow_nil column is nil, same as an unset bound. Anything else is
    # an error on that attribute and is not coerced to nil or 0.
    def authorization_integers_strict
      INTEGER_COLUMNS.each do |name, rule|
        message = strict_integer_message(
          public_send(:"#{name}_before_type_cast"),
          rule[:allow_nil],
          rule[:maximum]
        )
        errors.add(name, message) if message
      end
    end

    def strict_integer_message(raw, allow_nil, maximum)
      return if missing_integer_input?(raw, allow_nil)

      number = strict_integer(raw)
      return "is not an integer" if number.nil?
      return "must be greater than or equal to 0" if number.negative?
      return "must be less than or equal to #{maximum}" if maximum && number > maximum

      nil
    end

    def missing_integer_input?(raw, allow_nil)
      return false unless allow_nil

      raw.nil? || (raw.is_a?(::String) && raw.blank?)
    end

    def strict_integer(raw)
      return raw if raw.is_a?(::Integer)
      return unless raw.is_a?(::String) && raw.match?(INTEGER_DIGITS)

      raw.to_i
    end

    def authorization_dates_in_order
      from = authorized_from
      through = authorized_through
      return unless from.instance_of?(::Date) && through.instance_of?(::Date)
      return unless from > through

      errors.add(:authorized_from, "is after authorized_through")
    end

    def authorized_amount_not_negative
      cents = authorized_amount_cents
      return if cents.nil? || !cents.is_a?(::Numeric) || cents >= 0

      errors.add(:authorized_amount, "must be greater than or equal to 0")
    end

    def used_counters_within_authorized
      bounded_counter(:used_units, used_units, authorized_units)
      bounded_counter(:used_amount, used_amount_cents, authorized_amount_cents)
    end

    def bounded_counter(error_key, used, authorized)
      return unless used.is_a?(::Integer) && used.positive?

      if authorized.nil?
        errors.add(error_key, "cannot be recorded without an authorized value")
      elsif authorized.is_a?(::Integer) && used > authorized
        errors.add(error_key, "exceeds the authorized value")
      end
    end

    def validate_usage_arguments!(units, amount, on)
      raise ArgumentError, "record is not persisted" unless persisted?
      require_usage_date!(on)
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

    def require_usage_date!(on)
      raise ArgumentError, "on must be a Date" unless on.instance_of?(::Date)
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
      reason = authorized_usage_refusal(units, amount, on)
      raise AuthorizationUsageRefused.new(reason) if reason

      add_authorized_usage!(units, drawable_cents(amount))
    end

    # Remember nothing. When this draw's transaction rolls back, the
    # database still has every write that transaction did not undo.
    def add_authorized_usage!(units, cents)
      previous_units = used_units
      previous_cents = used_amount_cents
      register_usage_rollback
      write_usage_counters!(previous_units, previous_cents, units, cents)
    end

    def write_usage_counters!(previous_units, previous_cents, units, cents)
      self.used_units = previous_units + units
      self.used_amount_cents = previous_cents + cents
      save!
      self
    rescue StandardError
      restore_usage_counters(previous_units, previous_cents)
      raise
    end

    def register_usage_rollback
      self.class.current_transaction.after_rollback { restore_usage_counters_from_database }
    end

    # `id` only, so the tenant default scope is not required and must not
    # hide the row. A missing row is left untouched: there is no baseline
    # to invent. A destroyed or frozen record cannot take the write; skipping
    # it, and swallowing any other restore error, leaves the counters as they
    # are so the caller's exception (or ActiveRecord::Rollback) is what
    # escapes and every other after_rollback hook in the transaction still runs.
    def restore_usage_counters_from_database
      return if destroyed? || frozen?

      row = self.class.unscoped.where(id: id).pick(:used_units, :used_amount_cents, :updated_at)
      return if row.nil?

      units, cents, updated_at = row
      self.used_units = units
      self.used_amount_cents = cents
      self.updated_at = updated_at
      clear_attribute_changes(%w[used_units used_amount_cents updated_at])
    rescue StandardError
      Rails.logger.error("#{self.class.name} id=#{id} usage counter restore failed")
    end

    def restore_usage_counters(units, cents)
      self.used_units = units
      self.used_amount_cents = cents
      clear_attribute_changes(%w[used_units used_amount_cents])
    end

    def authorized_usage_refusal(units, amount, on)
      return :not_authorized unless status.to_s == "authorized"

      usage_validity_reason(on) || units_refusal(units) || amount_refusal(amount)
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

    # Nil amount is a units-only draw. A Money amount, even zero cents,
    # was given: with no cap that amount is undetermined. Zero against a
    # recorded cap draws nothing; more than what remains is insufficient.
    def amount_refusal(amount)
      return if amount.nil?
      return :amount_undetermined if authorized_amount_cents.nil?

      cents = drawable_cents(amount)
      return if cents <= 0

      :insufficient_amount if cents > remaining_amount_cents
    end

    def remaining_amount_cents
      return if authorized_amount_cents.nil?

      authorized_amount_cents - used_amount_cents
    end
  end
end
