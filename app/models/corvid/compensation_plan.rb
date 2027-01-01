# frozen_string_literal: true

module Corvid
  # corvid#1180: a versioned provider compensation plan. Rows are append-only.
  # A not-yet-effective plan may be destroyed; once effective_on has begun
  # anywhere on earth the row is locked. Missing tenant context fails closed.
  class CompensationPlan < Corvid::ApplicationRecord
    self.table_name = "corvid_compensation_plans"

    include TenantScoped
    include CurrencyImmutable

    PROVIDER_TOKEN = /\A[A-Za-z0-9._-]{1,64}\z/
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/

    has_many :components, class_name: "Corvid::CompensationPlanComponent",
             inverse_of: :compensation_plan, dependent: :destroy

    validates_associated :components
    validates :provider_token, :version, :effective_on, presence: true
    validates :version, uniqueness: { scope: [ :tenant_identifier, :provider_token ] }
    validate :provider_token_well_formed, :version_is_positive_integer
    validate :effective_on_is_date_or_iso, :tenant_matches_context
    validate :at_least_one_component, :unique_component_kinds

    before_validation :require_tenant_context!
    before_save :require_tenant_context!
    before_update { throw(:abort) }

    class << self
      def in_force(provider_token, on:)
        require_in_force_args!(provider_token, on)
        Corvid::TenantContext.require_tenant!
        latest_in_force_plan(provider_token, on)
      end

      def calendar_date(value)
        return value if value.instance_of?(::Date)
        return iso_calendar_date(value) if value.is_a?(::String)

        nil
      end

      private

      def require_in_force_args!(provider_token, on)
        raise ArgumentError, "on must be a Date" unless on.instance_of?(::Date)
        return if provider_token.is_a?(::String) && !provider_token.strip.empty?

        raise ArgumentError, "provider_token must be a non-blank String"
      end

      def latest_in_force_plan(provider_token, on)
        latest = applicable_plans(provider_token, on).maximum(:effective_on)
        return :none_in_force if latest.nil?

        plans = applicable_plans(provider_token, on).where(effective_on: latest).to_a
        return :none_in_force if plans.empty?
        return plans.first if plans.one?

        :ambiguous
      end

      def applicable_plans(provider_token, on)
        where(provider_token: provider_token).where(effective_on: ..on)
      end

      def iso_calendar_date(value)
        match = ISO_DATE.match(value)
        return if match.nil?

        year = match[:year].to_i
        month = match[:month].to_i
        day = match[:day].to_i
        ::Date.new(year, month, day) if ::Date.valid_date?(year, month, day)
      end
    end

    private

    def require_tenant_context!
      Corvid::TenantContext.require_tenant!
    end

    def provider_token_well_formed
      raw = provider_token_before_type_cast
      return if raw.is_a?(::String) && PROVIDER_TOKEN.match?(raw)

      errors.add(:provider_token, "is invalid")
    end

    def version_is_positive_integer
      raw = version_before_type_cast
      return if raw.instance_of?(::Integer) && raw.positive?

      errors.add(:version, "must be a positive Integer")
    end

    def effective_on_is_date_or_iso
      raw = effective_on_before_type_cast
      return if raw.nil?
      return if self.class.calendar_date(raw) && effective_on.is_a?(::Date)

      errors.add(:effective_on, "is not a valid date")
    end

    def tenant_matches_context
      context = Corvid::TenantContext.current_tenant_identifier
      return if context.nil? || tenant_identifier == context

      errors.add(:tenant_identifier, "must equal the current tenant context")
    end

    def at_least_one_component
      errors.add(:components, "must include at least one component") if live_components.empty?
    end

    def unique_component_kinds
      kinds = live_components.map(&:kind).compact
      return if kinds.tally.none? { |kind, count| kind != "fixed_adjustment" && count > 1 }

      errors.add(:components, "may include at most one component per kind except fixed_adjustment")
    end

    def live_components
      components.reject(&:marked_for_destruction?)
    end
  end
end
