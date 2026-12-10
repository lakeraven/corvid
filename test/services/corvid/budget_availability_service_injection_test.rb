# frozen_string_literal: true

require "test_helper"

# Per #222 / ADR 0005: BudgetAvailabilityService accepts an `adapter:`
# kwarg so per-tenant budget routing and per-test fakes can be
# injected without mutating the global Corvid.adapter.
class Corvid::BudgetAvailabilityServiceInjectionTest < ActiveSupport::TestCase
  TENANT = "tnt_budget_inject"

  # Minimal recording fake — every adapter call lands here so we can
  # assert routing went through the injected adapter rather than the
  # global.
  class RecordingAdapter
    attr_reader :calls

    def initialize
      @calls = []
    end

    def get_budget_summary
      @calls << [ :get_budget_summary ]
      { total_budget: 1_000_000.0, obligated: 100_000.0, remaining: 900_000.0 }
    end

    def create_obligation(referral_identifier, amount, params = {})
      @calls << [ :create_obligation, referral_identifier, amount, params ]
      Object.new.tap do |o|
        def o.success?; true; end
        def o.failure?; false; end
        def o.id; "obl_inj"; end
      end
    end
  end

  setup do
    @fake = RecordingAdapter.new
    @original_adapter = Corvid.adapter
  end

  teardown do
    Corvid.configure { |c| c.adapter = @original_adapter }
  end

  test "instance routes get_budget_summary through the injected adapter" do
    Corvid.configure { |c| c.adapter = poison_adapter }
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT, adapter: @fake)

    assert_equal 900_000.0, service.remaining_budget
    assert_equal 100_000.0, service.reserved_funds
    assert_equal 1_000_000.0, service.fiscal_year_budget
    assert_includes @fake.calls.map(&:first), :get_budget_summary
  end

  test "instance routes create_obligation through the injected adapter" do
    Corvid.configure { |c| c.adapter = poison_adapter }
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT, adapter: @fake)

    service.reserve_funds_if_available("rf_inj", 5_000)

    assert_equal :create_obligation, @fake.calls.last[0]
    assert_equal "rf_inj", @fake.calls.last[1]
  end

  test "class method accepts adapter: kwarg without touching the global" do
    Corvid.configure { |c| c.adapter = poison_adapter }

    Corvid::BudgetAvailabilityService.reserve_funds_if_available(
      "rf_cls", 1_000, {}, tenant: TENANT, adapter: @fake
    )

    assert_equal :create_obligation, @fake.calls.last[0]
  end

  test "class .remaining_budget without adapter kwarg falls back to Corvid.adapter (backward-compat)" do
    Corvid.configure { |c| c.adapter = @fake }

    Corvid::BudgetAvailabilityService.remaining_budget(tenant: TENANT)

    assert_includes @fake.calls.map(&:first), :get_budget_summary
  end

  test "check(referral) routes through the injected adapter for budget figures" do
    Corvid.configure { |c| c.adapter = poison_adapter }
    Corvid::TenantContext.with_tenant(TENANT) do
      ref = Corvid::PrcReferral.create!(
        case: Corvid::Case.create!(patient_identifier: "p_b", facility_identifier: "fac_b"),
        referral_identifier: "rf_check_#{SecureRandom.hex(4)}",
        estimated_cost_cents: 10_000,
        currency_iso: "USD"
      )

      result = Corvid::BudgetAvailabilityService.new(tenant: TENANT, adapter: @fake).check(ref)

      assert_equal 900_000.0, result.remaining_budget
      refute result.budget_unavailable?, "a real adapter summary must not read as unavailable"
      assert_equal 1_000_000.0, result.total_budget
      assert_includes @fake.calls.map(&:first), :get_budget_summary
    end
  end

  test "class .check(referral, adapter:) routes through the injected adapter via shim" do
    Corvid.configure { |c| c.adapter = poison_adapter }
    Corvid::TenantContext.with_tenant(TENANT) do
      ref = Corvid::PrcReferral.create!(
        case: Corvid::Case.create!(patient_identifier: "p_cs", facility_identifier: "fac_cs"),
        referral_identifier: "rf_classcheck_#{SecureRandom.hex(4)}",
        estimated_cost_cents: 50_000_00, # 50_000 USD — at the committee threshold
        currency_iso: "USD"
      )

      result = Corvid::BudgetAvailabilityService.check(ref, adapter: @fake)

      assert_equal 900_000.0, result.remaining_budget
      assert result.requires_committee_review,
             "50_000 USD is at COMMITTEE_REVIEW_THRESHOLD"
      assert_includes @fake.calls.map(&:first), :get_budget_summary
    end
  end

  # -- Edge cases: degraded adapter responses --------------------------------

  class NilSummaryAdapter
    def get_budget_summary; nil; end
  end

  class EmptySummaryAdapter
    def get_budget_summary; {}; end
  end

  # Remaining funds without a total: enough "remaining" to cover any small
  # cost, so a check that grants funds on remaining alone would say yes here.
  class RemainingOnlyAdapter
    def get_budget_summary; { remaining: 50_000.0 }; end
  end

  # A corrupt total must not count as budget data.
  class NegativeTotalAdapter
    def get_budget_summary; { total_budget: -5_000.0, remaining: 50_000.0 }; end
  end

  test "remaining_budget falls back to 0.0 when adapter returns nil" do
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT, adapter: NilSummaryAdapter.new)
    assert_equal 0.0, service.remaining_budget
    assert_equal 0.0, service.reserved_funds
  end

  test "fiscal_year_budget is unavailable (nil) when adapter returns nil" do
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT, adapter: NilSummaryAdapter.new)
    assert_nil service.fiscal_year_budget
  end

  test "fiscal_year_budget is unavailable (nil) when adapter returns an empty payload" do
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT, adapter: EmptySummaryAdapter.new)
    assert_nil service.fiscal_year_budget
    assert_equal 0.0, service.remaining_budget
    assert_equal 0.0, service.reserved_funds
  end

  test "check reports budget_unavailable and withholds funds when the adapter has no data" do
    Corvid::TenantContext.with_tenant(TENANT) do
      ref = Corvid::PrcReferral.create!(
        case: Corvid::Case.create!(patient_identifier: "p_na", facility_identifier: "fac_na"),
        referral_identifier: "rf_nobudget_#{SecureRandom.hex(4)}",
        estimated_cost_cents: 10_000,
        currency_iso: "USD"
      )

      result = Corvid::BudgetAvailabilityService.new(tenant: TENANT, adapter: NilSummaryAdapter.new).check(ref)

      assert result.budget_unavailable?, "no adapter data must read as unavailable, not as a budget"
      refute result.funds_available?
      refute result.budget_sufficient?
      assert_nil result.total_budget
    end
  end

  test "check withholds funds when remaining is sufficient but the total is unknown" do
    Corvid::TenantContext.with_tenant(TENANT) do
      ref = Corvid::PrcReferral.create!(
        case: Corvid::Case.create!(patient_identifier: "p_ro", facility_identifier: "fac_ro"),
        referral_identifier: "rf_remonly_#{SecureRandom.hex(4)}",
        estimated_cost_cents: 10_000,
        currency_iso: "USD"
      )

      result = Corvid::BudgetAvailabilityService.new(tenant: TENANT, adapter: RemainingOnlyAdapter.new).check(ref)

      assert result.budget_unavailable?
      refute result.funds_available?,
             "remaining alone must not grant funds when the fiscal-year total is unknown"
      refute result.budget_sufficient?
      assert_equal 50_000.0, result.remaining_budget
    end
  end

  test "a negative total reads as unavailable, not as budget data" do
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT, adapter: NegativeTotalAdapter.new)
    assert_nil service.fiscal_year_budget

    Corvid::TenantContext.with_tenant(TENANT) do
      ref = Corvid::PrcReferral.create!(
        case: Corvid::Case.create!(patient_identifier: "p_neg", facility_identifier: "fac_neg"),
        referral_identifier: "rf_negtotal_#{SecureRandom.hex(4)}",
        estimated_cost_cents: 10_000,
        currency_iso: "USD"
      )

      result = service.check(ref)

      assert result.budget_unavailable?
      refute result.funds_available?
    end
  end

  private

  def poison_adapter
    Object.new.tap do |o|
      def o.method_missing(name, *_a, **_kw)
        raise "Corvid.adapter (the global) was used unexpectedly: ##{name}"
      end

      def o.respond_to_missing?(_n, _p = false); true; end
    end
  end
end
