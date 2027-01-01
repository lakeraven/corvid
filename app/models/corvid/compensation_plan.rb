# frozen_string_literal: true

module Corvid
  # Versioned provider compensation plan (#1180). Append-only; missing tenant fails closed.
  class CompensationPlan < Corvid::ApplicationRecord
    self.table_name = "corvid_compensation_plans"
    include TenantScoped
    include CurrencyImmutable

    PROVIDER_TOKEN = /\A[A-Za-z0-9._-]{1,64}\z/
    CURRENCY_ISO = /\A[A-Z]{3}\z/
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/
    MAX_VERSION = 2_147_483_647

    has_many :components, class_name: "Corvid::CompensationPlanComponent", inverse_of: :compensation_plan
    validates_associated :components
    validates :provider_token, :version, :effective_on, presence: true
    validates :version, uniqueness: { scope: [ :tenant_identifier, :provider_token ] },
              if: :version_in_storage_range?
    validate :provider_token_well_formed, :version_is_positive_integer, :effective_on_is_date_or_iso,
             :tenant_matches_context, :at_least_one_component, :unique_component_kinds,
             :currency_iso_three_uppercase_letters
    before_validation { Corvid::TenantContext.require_tenant! }
    before_save { Corvid::TenantContext.require_tenant! }
    before_update { throw(:abort) }

    def self.in_force(provider_token, on:)
      raise ArgumentError, "on must be a Date" unless on.instance_of?(::Date)
      unless provider_token.is_a?(::String) && PROVIDER_TOKEN.match?(provider_token)
        raise ArgumentError, "provider_token must match PROVIDER_TOKEN"
      end

      latest_in_force_plan(Corvid::TenantContext.require_tenant!, provider_token, on)
    end

    def self.calendar_date(value)
      return value if value.instance_of?(::Date)
      return unless value.is_a?(::String) && (match = ISO_DATE.match(value))

      year, month, day = match[:year].to_i, match[:month].to_i, match[:day].to_i
      ::Date.new(year, month, day) if ::Date.valid_date?(year, month, day)
    end

    def self.latest_in_force_plan(tenant, provider_token, on)
      plans = unscoped.where(tenant_identifier: tenant, provider_token: provider_token, effective_on: ..on)
                      .order(effective_on: :desc).limit(2).to_a
      return :none_in_force if plans.empty?
      return :ambiguous if plans.size == 2 && plans.first.effective_on == plans.second.effective_on

      plans.first
    end
    private_class_method :latest_in_force_plan

    def destroy
      owned_by_current_tenant? && super
    end

    def delete
      owned_by_current_tenant? && super
    end

    private

    def owned_by_current_tenant?
      Corvid::TenantContext.require_tenant! == attribute_in_database("tenant_identifier")
    end

    def provider_token_well_formed
      raw = provider_token_before_type_cast
      errors.add(:provider_token, "is invalid") unless raw.is_a?(::String) && PROVIDER_TOKEN.match?(raw)
    end

    def version_is_positive_integer
      errors.add(:version, "must be a positive Integer") unless version_in_storage_range?
    end

    def version_in_storage_range?
      raw = version_before_type_cast
      raw.instance_of?(::Integer) && raw.positive? && raw <= MAX_VERSION
    end

    def effective_on_is_date_or_iso
      raw = effective_on_before_type_cast
      return if raw.nil? || (self.class.calendar_date(raw) && effective_on.is_a?(::Date))

      errors.add(:effective_on, "is not a valid date")
    end

    def tenant_matches_context
      context = Corvid::TenantContext.current_tenant_identifier
      return if context.nil? || tenant_identifier == context

      errors.add(:tenant_identifier, "must equal the current tenant context")
    end

    def at_least_one_component
      return if components.any? { |component| !component.marked_for_destruction? }

      errors.add(:components, "must include at least one component")
    end

    def unique_component_kinds
      kinds = components.reject(&:marked_for_destruction?).map(&:kind).compact
      return if kinds.tally.none? { |kind, count| kind != "fixed_adjustment" && count > 1 }

      errors.add(:components, "may include at most one component per kind except fixed_adjustment")
    end

    def currency_iso_three_uppercase_letters
      raw = currency_iso_before_type_cast
      return if raw.blank?
      return if raw.is_a?(::String) && CURRENCY_ISO.match?(raw)

      errors.add(:currency_iso, "must be three uppercase letters")
    end
  end
end
