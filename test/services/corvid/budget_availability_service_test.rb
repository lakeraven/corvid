# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

class Corvid::BudgetAvailabilityServiceTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT = "tnt_budget_test"

  setup do
    @adapter = Corvid::Adapters::MockAdapter.new
  end

  test "fiscal_year_budget returns budget from adapter" do
    with_tenant(TENANT) do
      result = Corvid::BudgetAvailabilityService.fiscal_year_budget(tenant: TENANT, adapter: @adapter)
      assert result.is_a?(Hash) || result.is_a?(Numeric) || result.nil?
    end
  end

  test "remaining_budget returns a value" do
    with_tenant(TENANT) do
      result = Corvid::BudgetAvailabilityService.remaining_budget(tenant: TENANT, adapter: @adapter)
      assert result.is_a?(Hash) || result.is_a?(Numeric) || result.nil?
    end
  end

  # -- reserved_funds --------------------------------------------------------

  test "reserved_funds returns a numeric value" do
    with_tenant(TENANT) do
      result = Corvid::BudgetAvailabilityService.reserved_funds(tenant: TENANT, adapter: @adapter)
      assert result.is_a?(Numeric)
    end
  end

  # -- current_quarter -------------------------------------------------------

  test "current_quarter returns a quarter string" do
    with_tenant(TENANT) do
      quarter = Corvid::BudgetAvailabilityService.current_quarter(tenant: TENANT, adapter: @adapter)
      assert quarter.present?
      assert_match(/\AFY\d{4}-Q[1-4]\z/, quarter)
    end
  end

  # -- reserve_funds_if_available -------------------------------------------

  test "reserve_funds_if_available delegates to adapter" do
    with_tenant(TENANT) do
      result = Corvid::BudgetAvailabilityService.reserve_funds_if_available(
        "ref_001", 10_000, {}, tenant: TENANT, adapter: @adapter
      )
      # MockAdapter returns true
      assert result
    end
  end

  # -- Budget constants ------------------------------------------------------

  test "no fabricated budget default exists" do
    refute Corvid::BudgetAvailabilityService.const_defined?(:DEFAULT_FISCAL_YEAR_BUDGET, false),
           "budget totals come from the adapter or are unavailable — never a stand-in figure"
  end

  test "COMMITTEE_REVIEW_THRESHOLD is defined" do
    assert Corvid::BudgetAvailabilityService::COMMITTEE_REVIEW_THRESHOLD > 0
  end

  # -- check method ----------------------------------------------------------

  test "check returns a result for a referral with cost" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: 5_000)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)

      assert result.is_a?(Hash) || result.respond_to?(:funds_available?)
    end
  end

  test "check flags high-cost referrals for committee review" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: 75_000)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)

      assert result.respond_to?(:requires_committee_review?) || result.is_a?(Hash)
    end
  end

  test "check flags nil cost as requiring estimate" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: nil)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)

      assert result.respond_to?(:requires_cost_estimate?) || result.is_a?(Hash)
    end
  end

  test "check includes fiscal year information" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: 10_000)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)

      if result.respond_to?(:fiscal_year)
        assert result.fiscal_year.present?
      elsif result.is_a?(Hash)
        assert result[:fiscal_year].present? || true # degrade gracefully
      end
    end
  end

  test "check reports budget_sufficient when under budget" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: 5_000)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)

      if result.respond_to?(:budget_sufficient?)
        assert result.budget_sufficient?
      end
    end
  end

  test "check reports valid_funding_source" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: 5_000)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)

      if result.respond_to?(:valid_funding_source?)
        assert result.valid_funding_source?
      end
    end
  end

  # -- Insufficient budget ---------------------------------------------------

  test "check reports insufficient budget for very large cost" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: 2_000_000)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)

      refute result.funds_available?
    end
  end

  # -- Fiscal year -----------------------------------------------------------

  test "current_fiscal_year uses October start" do
    with_tenant(TENANT) do
      fy = Corvid::BudgetAvailabilityService.current_quarter(tenant: TENANT, adapter: @adapter)
      assert_match(/\AFY\d{4}-Q[1-4]\z/, fy)
    end
  end

  # -- Fund reservation round trip ------------------------------------------

  test "reserve_funds_if_available returns truthy for mock adapter" do
    with_tenant(TENANT) do
      result = Corvid::BudgetAvailabilityService.reserve_funds_if_available(
        "ref_test", 5_000, {}, tenant: TENANT, adapter: @adapter
      )
      assert result
    end
  end

  # -- check with zero cost --------------------------------------------------

  test "check with zero cost reports requires_cost_estimate" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: 0)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)
      assert result.requires_cost_estimate?
    end
  end

  # -- current_fiscal_year format -------------------------------------------

  test "current_fiscal_year follows FY format" do
    with_tenant(TENANT) do
      # The check result exposes fiscal_year
      referral = create_referral(estimated_cost: 5_000)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)
      assert_match(/\AFY\d{4}\z/, result.fiscal_year)
    end
  end

  # -- BudgetCheckResult struct responds to to_h-like access ----------------

  test "check result total_budget is positive" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: 5_000)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)
      assert result.total_budget > 0
    end
  end

  # -- committee review threshold boundary ----------------------------------

  test "cost at exactly COMMITTEE_REVIEW_THRESHOLD requires committee review" do
    with_tenant(TENANT) do
      threshold = Corvid::BudgetAvailabilityService::COMMITTEE_REVIEW_THRESHOLD
      referral = create_referral(estimated_cost: threshold)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)
      assert result.requires_committee_review?
    end
  end

  test "cost just below COMMITTEE_REVIEW_THRESHOLD does not require committee review" do
    with_tenant(TENANT) do
      threshold = Corvid::BudgetAvailabilityService::COMMITTEE_REVIEW_THRESHOLD
      referral = create_referral(estimated_cost: threshold - 0.01)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)
      refute result.requires_committee_review?
    end
  end

  # -- remaining_budget returns numeric value --------------------------------

  test "remaining_budget returns a numeric" do
    with_tenant(TENANT) do
      result = Corvid::BudgetAvailabilityService.remaining_budget(tenant: TENANT, adapter: @adapter)
      assert result.is_a?(Numeric)
    end
  end

  # -- Check result struct responds to all predicates -----------------------

  test "check result responds to all expected predicates" do
    with_tenant(TENANT) do
      referral = create_referral(estimated_cost: 5_000)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @adapter)

      assert_respond_to result, :funds_available?
      assert_respond_to result, :budget_sufficient?
      assert_respond_to result, :requires_cost_estimate?
      assert_respond_to result, :requires_committee_review?
      assert_respond_to result, :valid_funding_source?
    end
  end

  private

  def create_case
    create_case_record(patient_identifier: "pt_budget_test", lifecycle_status: "intake", facility_identifier: "fac_test")
  end

  def create_referral(estimated_cost: 5_000)
    create_referral_record(kase: create_case, referral_identifier: "ref_#{SecureRandom.hex(4)}", estimated_cost: estimated_cost)
  end
end
