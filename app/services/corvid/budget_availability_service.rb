# frozen_string_literal: true

module Corvid
  # Adapter-backed budget check. `tenant:` is required and a blank value
  # raises MissingTenantContextError; TenantContext is never read to fill
  # one in. `facility:` is optional and a blank value is stored as nil.
  # The adapter is injected (`adapter:`, default `Corvid.adapter`) and
  # `get_budget_summary` is called with no arguments. `#check` raises
  # CrossTenantAccessError before any adapter call when the referral tenant
  # is blank or different, when this service has a facility and the referral
  # facility does not match, when a referral that is not a new record is
  # missing its persisted row (a destroyed referral is refused) or the
  # persisted tenant disagrees with the service or the in-memory value, or
  # when the ambient tenant conflicts, then runs inside
  # TenantContext.with_tenant so model scopes use this service's tenant.
  # Facility is checked only when the service is scoped to a facility.
  # Inside that block `#check` still reads the summary only through
  # `remaining_budget` and `fiscal_year_budget`; a nested `with_tenant` for
  # the same tenant does not add a fetch. Those two, `reserved_funds`, and
  # `reserve_funds_if_available` each refuse a conflicting ambient tenant
  # before any adapter call and then run inside `with_service_tenant`.
  # `current_quarter` does neither. `check` is tenant-scoped only
  # (`facility: nil`); the other class methods require `tenant:`.
  class BudgetAvailabilityService
    include ExplicitTenantScope

    COMMITTEE_REVIEW_THRESHOLD = CommitteeEligibilityPolicy::DEFAULT_THRESHOLD

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil, adapter: Corvid.adapter)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      @adapter = adapter
    end

    # nil means the adapter has no budget data — "unknown", never a
    # stand-in figure. Callers surface unavailability rather than a
    # fictional total.
    def fiscal_year_budget
      guard_ambient_tenant!
      with_service_tenant { fiscal_year_budget_within_tenant }
    end

    def reserved_funds
      guard_ambient_tenant!
      with_service_tenant { reserved_funds_within_tenant }
    end

    def remaining_budget
      guard_ambient_tenant!
      with_service_tenant { remaining_budget_within_tenant }
    end

    def reserve_funds_if_available(referral_identifier, amount, params = {})
      guard_ambient_tenant!
      # Adapter wire format expects a numeric amount; convert at the
      # boundary so callers can pass either a Money or a Numeric.
      numeric_amount = amount.respond_to?(:to_d) ? amount.to_d : amount
      with_service_tenant do
        @adapter.create_obligation(referral_identifier, numeric_amount, params)
      end
    end

    def current_quarter
      month = Date.current.month
      year = Date.current.year
      case month
      when 10, 11, 12 then "FY#{year + 1}-Q1"
      when 1, 2, 3 then "FY#{year}-Q2"
      when 4, 5, 6 then "FY#{year}-Q3"
      when 7, 8, 9 then "FY#{year}-Q4"
      end
    end

    def check(referral)
      guard_referral!(referral)
      with_service_tenant { check_within_tenant(referral) }
    end

    # Class-method shims. `check` is tenant-scoped only: it builds from the
    # referral's tenant with `facility: nil`. The other shims require
    # `tenant:` and accept `facility:`.
    class << self
      def fiscal_year_budget(tenant:, facility: nil, adapter: Corvid.adapter)
        new(tenant: tenant, facility: facility, adapter: adapter).fiscal_year_budget
      end

      def reserved_funds(tenant:, facility: nil, adapter: Corvid.adapter)
        new(tenant: tenant, facility: facility, adapter: adapter).reserved_funds
      end

      def remaining_budget(tenant:, facility: nil, adapter: Corvid.adapter)
        new(tenant: tenant, facility: facility, adapter: adapter).remaining_budget
      end

      def reserve_funds_if_available(referral_identifier, amount, params = {}, tenant:, facility: nil, adapter: Corvid.adapter)
        new(tenant: tenant, facility: facility, adapter: adapter)
          .reserve_funds_if_available(referral_identifier, amount, params)
      end

      def current_quarter(tenant:, facility: nil, adapter: Corvid.adapter)
        new(tenant: tenant, facility: facility, adapter: adapter).current_quarter
      end

      def check(referral, adapter: Corvid.adapter)
        new(
          tenant: referral.tenant_identifier,
          facility: nil,
          adapter: adapter
        ).check(referral)
      end
    end

    private

    def fiscal_year_budget_within_tenant
      summary = @adapter.get_budget_summary
      return nil unless summary

      total = (summary[:total_budget] || summary[:total]).to_f
      total.positive? ? total : nil
    end

    def reserved_funds_within_tenant
      summary = @adapter.get_budget_summary
      return 0.0 unless summary

      summary[:obligated]&.to_f || 0.0
    end

    def remaining_budget_within_tenant
      summary = @adapter.get_budget_summary
      return 0.0 unless summary

      summary[:remaining]&.to_f || 0.0
    end

    def check_within_tenant(referral)
      # Budget figures are still numeric (USD-equivalent dollars). Coerce
      # estimated_cost (now a Money) to BigDecimal-of-dollars so all the
      # comparisons below work without a per-call currency match check.
      # Multi-currency budgeting would belong on the tenant config when
      # we have a concrete non-USD case.
      cost = referral.estimated_cost
      cost_dollars = cost.respond_to?(:to_d) ? cost.to_d : cost
      budget = remaining_budget
      total = fiscal_year_budget

      BudgetCheckResult.new(
        funds_available: total.present? && cost_dollars.present? && cost_dollars > 0 && budget >= cost_dollars,
        budget_sufficient: total.present? && cost_dollars.present? && budget >= cost_dollars,
        budget_unavailable: total.nil?,
        remaining_budget: budget,
        total_budget: total,
        fiscal_year: current_fiscal_year,
        requires_cost_estimate: cost_dollars.nil? || cost_dollars <= 0,
        requires_committee_review: CommitteeEligibilityPolicy.new(
          cost: cost_dollars,
          priority: nil,
          flagged: false,
          threshold: COMMITTEE_REVIEW_THRESHOLD
        ).over_threshold?,
        valid_funding_source: true
      )
    end

    def current_fiscal_year
      year = Date.current.year
      Date.current.month >= 10 ? "FY#{year + 1}" : "FY#{year}"
    end

    BudgetCheckResult = Struct.new(
      :funds_available, :budget_sufficient, :budget_unavailable,
      :remaining_budget, :total_budget,
      :fiscal_year, :requires_cost_estimate, :requires_committee_review,
      :valid_funding_source,
      keyword_init: true
    ) do
      def funds_available?
        funds_available
      end

      def budget_unavailable?
        budget_unavailable
      end

      def budget_sufficient?
        budget_sufficient
      end

      def requires_cost_estimate?
        requires_cost_estimate
      end

      def requires_committee_review?
        requires_committee_review
      end

      def valid_funding_source?
        valid_funding_source
      end
    end
  end
end
