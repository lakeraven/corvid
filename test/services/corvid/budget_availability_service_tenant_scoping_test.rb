# frozen_string_literal: true

require "test_helper"
require "timeout"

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

  class TenantSnapshotAdapter < RecordingAdapter
    attr_reader :tenant_during_calls

    def initialize
      super
      @tenant_during_calls = []
    end

    def get_budget_summary
      @tenant_during_calls << Corvid::TenantContext.current_tenant_identifier
      super
    end

    def create_obligation(referral_identifier, amount, params = {})
      @tenant_during_calls << Corvid::TenantContext.current_tenant_identifier
      super(referral_identifier, amount, params)
    end
  end

  class RaisingSummaryAdapter < RecordingAdapter
    def get_budget_summary
      raise RuntimeError, "adapter budget summary failed"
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

  test "check raises CrossTenantAccessError when persisted tenant differs from in-memory tenant" do
    referral = persisted_referral_with_unsaved_tenant(
      persisted_tenant: TENANT_A, unsaved_tenant: TENANT_B, facility: FACILITY_A
    )
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_B, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.check(referral) }
    assert_empty @fake.calls
  end

  test "check raises CrossTenantAccessError when the persisted referral row is missing" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 10_000)
    end
    Corvid::TenantContext.reset!
    Corvid::ReferralStatusSync.unscoped.where(prc_referral_id: referral.id).delete_all
    Corvid::PrcReferral.unscoped.where(id: referral.id).delete_all

    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.check(referral) }
    assert_empty @fake.calls
  end

  test "check raises CrossTenantAccessError for destroyed referral with zero adapter calls" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 10_000)
      referral.destroy
    end
    Corvid::TenantContext.reset!

    assert referral.destroyed?
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.check(referral) }
    assert_empty @fake.calls
  end

  test "check calls get_budget_summary twice when the summary reads are nested" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 50_000_00)
    end
    Corvid::TenantContext.reset!

    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)
    result = service.check(referral)

    assert_equal 900_000.0, result.remaining_budget
    assert_equal 1_000_000.0, result.total_budget
    assert_equal 2, @fake.calls.count { |call| call == [ :get_budget_summary ] }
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

  # -- non-referral methods: ambient vs explicit tenant ------------------------

  test "remaining_budget raises CrossTenantAccessError when ambient tenant conflicts with zero adapter calls" do
    Corvid::TenantContext.current_tenant_identifier = TENANT_B
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.remaining_budget }
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  test "reserved_funds raises CrossTenantAccessError when ambient tenant conflicts with zero adapter calls" do
    Corvid::TenantContext.current_tenant_identifier = TENANT_B
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.reserved_funds }
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  test "fiscal_year_budget raises CrossTenantAccessError when ambient tenant conflicts with zero adapter calls" do
    Corvid::TenantContext.current_tenant_identifier = TENANT_B
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.fiscal_year_budget }
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  test "reserve_funds_if_available raises CrossTenantAccessError when ambient tenant conflicts with zero adapter calls" do
    Corvid::TenantContext.current_tenant_identifier = TENANT_B
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) do
      service.reserve_funds_if_available("rf_budget_scope_001", 100.0)
    end
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  test "class remaining_budget raises CrossTenantAccessError when ambient tenant conflicts" do
    Corvid::TenantContext.current_tenant_identifier = TENANT_B

    assert_raises(Corvid::CrossTenantAccessError) do
      Corvid::BudgetAvailabilityService.remaining_budget(tenant: TENANT_A, adapter: @fake)
    end
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  test "class reserved_funds raises CrossTenantAccessError when ambient tenant conflicts" do
    Corvid::TenantContext.current_tenant_identifier = TENANT_B

    assert_raises(Corvid::CrossTenantAccessError) do
      Corvid::BudgetAvailabilityService.reserved_funds(tenant: TENANT_A, adapter: @fake)
    end
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  test "class fiscal_year_budget raises CrossTenantAccessError when ambient tenant conflicts" do
    Corvid::TenantContext.current_tenant_identifier = TENANT_B

    assert_raises(Corvid::CrossTenantAccessError) do
      Corvid::BudgetAvailabilityService.fiscal_year_budget(tenant: TENANT_A, adapter: @fake)
    end
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  test "class reserve_funds_if_available raises CrossTenantAccessError when ambient tenant conflicts" do
    Corvid::TenantContext.current_tenant_identifier = TENANT_B

    assert_raises(Corvid::CrossTenantAccessError) do
      Corvid::BudgetAvailabilityService.reserve_funds_if_available(
        "rf_budget_scope_002", 50.0, {}, tenant: TENANT_A, adapter: @fake
      )
    end
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  test "remaining_budget runs adapter under service tenant and restores nil ambient" do
    snapshot = TenantSnapshotAdapter.new
    assert_nil Corvid::TenantContext.current_tenant_identifier

    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: snapshot)
    assert_equal 900_000.0, service.remaining_budget

    assert_equal [ TENANT_A ], snapshot.tenant_during_calls
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "check restores nil ambient tenant when adapter raises after guard passes" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A, estimated_cost_cents: 10_000)
    end
    Corvid::TenantContext.reset!
    assert_nil Corvid::TenantContext.current_tenant_identifier

    raising = RaisingSummaryAdapter.new
    service = Corvid::BudgetAvailabilityService.new(tenant: TENANT_A, adapter: raising)

    assert_raises(RuntimeError) { service.check(referral) }
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  private

  def persisted_referral_with_unsaved_tenant(persisted_tenant:, unsaved_tenant:, facility:)
    referral = nil
    Corvid::TenantContext.with_tenant(persisted_tenant) do
      referral = build_referral(facility: facility, estimated_cost_cents: 10_000)
    end
    Corvid::TenantContext.reset!
    referral.tenant_identifier = unsaved_tenant
    referral
  end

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
