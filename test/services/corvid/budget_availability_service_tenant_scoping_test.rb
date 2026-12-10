# frozen_string_literal: true

require "test_helper"

class Corvid::BudgetAvailabilityServiceTenantScopingTest < ActiveSupport::TestCase
  TENANT_A = "tnt_budget_scope_a"
  TENANT_B = "tnt_budget_scope_b"
  FACILITY_A = "fac_budget_scope_a"
  FACILITY_B = "fac_budget_scope_b"
  AMBIENT_TENANT = "tnt_budget_ambient"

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
      end
    end
  end

  setup do
    @fake = RecordingAdapter.new
    Corvid::TenantContext.reset!
  end

  teardown do
    Corvid::TenantContext.reset!
  end

  # -- constructor -----------------------------------------------------------

  test "omitting tenant keyword raises ArgumentError" do
    assert_raises(ArgumentError) do
      Corvid::BudgetAvailabilityService.new(adapter: @fake)
    end
  end

  test "nil tenant raises MissingTenantContextError even when ambient tenant is set" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::BudgetAvailabilityService.new(tenant: nil, adapter: @fake)
    end
  end

  test "empty tenant raises MissingTenantContextError even when ambient tenant is set" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::BudgetAvailabilityService.new(tenant: "", adapter: @fake)
    end
  end

  test "whitespace-only tenant raises MissingTenantContextError even when ambient tenant is set" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::BudgetAvailabilityService.new(tenant: "   \t  ", adapter: @fake)
    end
  end

  test "tenant and facility readers return constructor values" do
    service = Corvid::BudgetAvailabilityService.new(
      tenant: TENANT_A, facility: FACILITY_A, adapter: @fake
    )
    assert_equal TENANT_A, service.tenant
    assert_equal FACILITY_A, service.facility
  end

  test "blank facility is normalised to nil on reader" do
    service = Corvid::BudgetAvailabilityService.new(
      tenant: TENANT_A, facility: "  ", adapter: @fake
    )
    assert_nil service.facility
  end

  # -- check: cross-tenant / facility ----------------------------------------

  test "check raises CrossTenantAccessError for referral in another tenant with zero adapter calls" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 10_000)
    end

    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_B, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) do
      service.check(referral)
    end
    assert_empty @fake.calls
  end

  test "check raises CrossTenantAccessError when facility scoped service sees another facility" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_B, estimated_cost_cents: 10_000)
    end

    service = Corvid::BudgetAvailabilityService.new(
      tenant: TENANT_A, facility: FACILITY_A, adapter: @fake
    )

    assert_raises(Corvid::CrossTenantAccessError) do
      service.check(referral)
    end
    assert_empty @fake.calls
  end

  test "check raises CrossTenantAccessError when referral tenant_identifier is blank" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 10_000)
      referral.update_column(:tenant_identifier, "")
    end

    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) do
      service.check(referral)
    end
    assert_empty @fake.calls
  end

  test "check raises CrossTenantAccessError when ambient tenant conflicts with service tenant" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 10_000)
    end

    Corvid::TenantContext.current_tenant_identifier = TENANT_B
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) do
      service.check(referral)
    end
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  # -- check: ambient unset restore ------------------------------------------

  test "check with unset ambient tenant runs under service tenant and leaves ambient nil" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 50_000_00)
    end

    assert_nil Corvid::TenantContext.current_tenant_identifier

    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)
    result = service.check(referral)

    assert_equal 900_000.0, result.remaining_budget
    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_includes @fake.calls.map(&:first), :get_budget_summary
  end

  test "check restores nil ambient tenant after CrossTenantAccessError" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 10_000)
    end

    assert_nil Corvid::TenantContext.current_tenant_identifier
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_B, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.check(referral) }
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  # -- class shims -----------------------------------------------------------

  test "class check derives tenant from referral columns without TenantContext" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 10_000)
    end

    Corvid::TenantContext.reset!
    result = Corvid::BudgetAvailabilityService.check(referral, adapter: @fake)

    assert_equal 900_000.0, result.remaining_budget
    assert_includes @fake.calls.map(&:first), :get_budget_summary
  end

  test "class check raises MissingTenantContextError when referral tenant_identifier is blank" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 10_000)
      referral.update_column(:tenant_identifier, "")
    end

    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::BudgetAvailabilityService.check(referral, adapter: @fake)
    end
    assert_empty @fake.calls
  end

  test "non-referral class shim omitting tenant raises ArgumentError" do
    assert_raises(ArgumentError) do
      Corvid::BudgetAvailabilityService.remaining_budget(adapter: @fake)
    end
  end

  test "non-referral class shim with blank tenant raises MissingTenantContextError" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::BudgetAvailabilityService.fiscal_year_budget(tenant: "  ", adapter: @fake)
    end
  end

  test "non-referral class shims accept explicit tenant and facility" do
    assert_equal 900_000.0,
                 Corvid::BudgetAvailabilityService.remaining_budget(tenant: TENANT_A, adapter: @fake)
    assert_equal 1_000_000.0,
                 Corvid::BudgetAvailabilityService.fiscal_year_budget(tenant: TENANT_A, adapter: @fake)
  end

  # -- outcome parity --------------------------------------------------------

  test "same-tenant check outcome matches class shim for identical referral" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(
        facility: FACILITY_A,
        estimated_cost_cents: 50_000_00
      )
    end

    instance = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)
    Corvid::TenantContext.reset!
    via_instance = instance.check(referral)

    @fake.calls.clear
    via_class = Corvid::BudgetAvailabilityService.check(referral, adapter: @fake)

    %i[
      funds_available budget_sufficient budget_unavailable remaining_budget
      total_budget fiscal_year requires_cost_estimate requires_committee_review
      valid_funding_source
    ].each do |field|
      assert_equal via_instance.public_send(field), via_class.public_send(field), "mismatch on #{field}"
    end
  end

  test "get_budget_summary is invoked with no arguments on injected fake" do
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)
    service.remaining_budget
    assert_equal [ [ :get_budget_summary ] ], @fake.calls
  end

  private

  def build_referral(facility:, estimated_cost_cents:)
    Corvid::PrcReferral.create!(
      case: Corvid::Case.create!(
        patient_identifier: "pt_#{SecureRandom.hex(3)}",
        facility_identifier: facility
      ),
      referral_identifier: "rf_#{SecureRandom.hex(4)}",
      facility_identifier: facility,
      estimated_cost_cents: estimated_cost_cents,
      currency_iso: "USD"
    )
  end
end
