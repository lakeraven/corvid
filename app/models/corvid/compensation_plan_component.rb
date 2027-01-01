# frozen_string_literal: true

module Corvid
  # One pay rule on a compensation plan. Value fields are kind-specific;
  # every field that does not belong to the kind must stay nil.
  class CompensationPlanComponent < Corvid::ApplicationRecord
    self.table_name = "corvid_compensation_plan_components"

    include TenantScoped
    include CurrencyImmutable

    KINDS = %w[
      base_salary wrvu_rate collections_percentage per_encounter per_shift fixed_adjustment
    ].freeze
    PERIODS = %w[weekly biweekly semimonthly monthly annual].freeze
    VALUE_FIELDS = %i[amount_cents period rate_per_wrvu wrvu_threshold collections_fraction].freeze
    REQUIRED_FIELDS = {
      "base_salary" => %i[amount_cents period],
      "wrvu_rate" => %i[rate_per_wrvu wrvu_threshold],
      "collections_percentage" => %i[collections_fraction],
      "per_encounter" => %i[amount_cents],
      "per_shift" => %i[amount_cents],
      "fixed_adjustment" => %i[amount_cents]
    }.freeze
    DECIMAL_SCALES = { rate_per_wrvu: 4, wrvu_threshold: 2, collections_fraction: 6 }.freeze
    DECIMAL_MAX = {
      rate_per_wrvu: BigDecimal("99999999.9999"),
      wrvu_threshold: BigDecimal("9999999999.99"),
      collections_fraction: BigDecimal("1")
    }.freeze
    MAX_AMOUNT_CENTS = 9_223_372_036_854_775_807
    MIN_AMOUNT_CENTS = -9_223_372_036_854_775_808
    DECIMAL_STRING = /\A-?\d+(?:\.\d+)?\z/

    belongs_to :compensation_plan, class_name: "Corvid::CompensationPlan", inverse_of: :components

    # monetize is not used: its amount= writer silently converts a Float into cents.
    def amount
      return nil if amount_cents.nil?

      Money.new(amount_cents, currency_iso)
    end

    validates :kind, inclusion: { in: KINDS }
    validate :currency_matches_plan, :tenant_matches_plan, :kind_fields
    validate :amount_cents_is_integer, :decimal_fields

    before_validation :require_tenant_context!
    before_validation :copy_plan_defaults
    before_save :require_tenant_context!
    before_update { throw(:abort) }

    private

    def require_tenant_context!
      Corvid::TenantContext.require_tenant!
    end

    def copy_plan_defaults
      self.currency_iso = compensation_plan.currency_iso if currency_iso.blank? && compensation_plan
      self.tenant_identifier ||= compensation_plan&.tenant_identifier
    end

    def currency_matches_plan
      return if compensation_plan.nil? || currency_iso.blank?
      return if currency_iso == compensation_plan.currency_iso

      errors.add(:currency_iso, "must match the plan")
    end

    def tenant_matches_plan
      return if compensation_plan.nil? || tenant_identifier.blank?
      return if tenant_identifier == compensation_plan.tenant_identifier

      errors.add(:tenant_identifier, "must match the plan")
    end

    def kind_fields
      required = REQUIRED_FIELDS[kind]
      return if required.nil?

      required.each { |field| errors.add(field, "can't be blank") if public_send(field).nil? }
      (VALUE_FIELDS - required).each { |field| errors.add(field, "must be nil") unless public_send(field).nil? }
      period_listed if kind == "base_salary"
      amount_cents_in_kind_range if required.include?(:amount_cents)
    end

    def period_listed
      raw = period_before_type_cast
      return if raw.nil? || PERIODS.include?(raw)

      errors.add(:period, "is not included in the list")
    end

    def amount_cents_in_kind_range
      return unless amount_cents.instance_of?(::Integer)

      if kind == "fixed_adjustment"
        errors.add(:amount_cents, "must be nonzero") if amount_cents.zero?
      elsif amount_cents.negative?
        errors.add(:amount_cents, "must be greater than or equal to 0")
      end
    end

    def amount_cents_is_integer
      raw = amount_cents_before_type_cast
      return if raw.nil?
      return if raw.instance_of?(::Integer) && raw.between?(MIN_AMOUNT_CENTS, MAX_AMOUNT_CENTS)

      errors.add(:amount_cents, "must be an Integer number of cents")
    end

    def decimal_fields
      DECIMAL_SCALES.each_key { |field| validate_decimal(field) }
    end

    def validate_decimal(field)
      raw = public_send(:"#{field}_before_type_cast")
      return if raw.nil?

      parsed = parse_decimal(raw)
      return errors.add(field, "is invalid") if parsed.nil?
      return errors.add(field, "has too many decimal places") if parsed != parsed.round(DECIMAL_SCALES[field])

      validate_decimal_range(field, parsed)
    end

    def validate_decimal_range(field, parsed)
      too_small = field == :collections_fraction ? parsed <= 0 : parsed.negative?
      errors.add(field, "is out of range") if too_small || parsed > DECIMAL_MAX[field]
    end

    def parse_decimal(raw)
      return BigDecimal(raw) if raw.instance_of?(::Integer)
      return raw if raw.instance_of?(::BigDecimal) && raw.finite?
      return unless raw.instance_of?(::String) && DECIMAL_STRING.match?(raw)

      BigDecimal(raw)
    end
  end
end
