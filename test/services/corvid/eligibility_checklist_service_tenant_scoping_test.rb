# frozen_string_literal: true

require "test_helper"

class Corvid::EligibilityChecklistServiceTenantScopingTest < ActiveSupport::TestCase
  TENANT_A = "tnt_elig_scope_a"
  TENANT_B = "tnt_elig_scope_b"
  FACILITY_A = "fac_elig_scope_a"
  FACILITY_B = "fac_elig_scope_b"
  AMBIENT_TENANT = "tnt_elig_ambient"

  class RecordingAdapter
    attr_reader :calls

    def initialize
      @calls = []
    end

    def verify_tribal_enrollment(patient_id)
      @calls << [ :verify_tribal_enrollment, patient_id ]
      { enrolled: true, confidence: :verified }
    end

    def verify_identity_documents(patient_id)
      @calls << [ :verify_identity_documents, patient_id ]
      { ssn_present: true, dob_present: true }
    end

    def verify_residency(patient_id)
      @calls << [ :verify_residency, patient_id ]
      { on_reservation: true }
    end

    def get_coverages(patient_id)
      @calls << [ :get_coverages, patient_id ]
      [ { plan: "Test" } ]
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
      Corvid::EligibilityChecklistService.new(adapter: @fake)
    end
  end

  test "nil tenant raises MissingTenantContextError even when ambient tenant is set" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::EligibilityChecklistService.new(tenant: nil, adapter: @fake)
    end
  end

  test "blank tenant raises MissingTenantContextError even when ambient tenant is set" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::EligibilityChecklistService.new(tenant: "", adapter: @fake)
    end
  end

  test "whitespace-only tenant raises MissingTenantContextError even when ambient tenant is set" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::EligibilityChecklistService.new(tenant: "  ", adapter: @fake)
    end
  end

  test "tenant and facility readers return constructor values" do
    service = Corvid::EligibilityChecklistService.new(
      tenant: TENANT_A, facility: FACILITY_A, adapter: @fake
    )
    assert_equal TENANT_A, service.tenant
    assert_equal FACILITY_A, service.facility
  end

  # -- populate! ---------------------------------------------------------------

  test "populate! raises CrossTenantAccessError for cross-tenant referral with zero adapter calls and no checklist row" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end
    before = Corvid::EligibilityChecklist.unscoped.count

    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_B, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.populate!(referral) }

    assert_empty @fake.calls
    assert_equal before, Corvid::EligibilityChecklist.unscoped.count
  end

  test "populate! raises CrossTenantAccessError on facility mismatch" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_B)
    end

    service = Corvid::EligibilityChecklistService.new(
      tenant: TENANT_A, facility: FACILITY_A, adapter: @fake
    )

    assert_raises(Corvid::CrossTenantAccessError) { service.populate!(referral) }
    assert_empty @fake.calls
  end

  test "populate! with unset ambient tenant restores nil after success" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end

    assert_nil Corvid::TenantContext.current_tenant_identifier
    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_A, adapter: @fake)
    checklist = service.populate!(referral)

    assert checklist.persisted?
    assert_nil Corvid::TenantContext.current_tenant_identifier
    refute_empty @fake.calls
  end

  test "populate! raises CrossTenantAccessError when ambient tenant conflicts" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end

    Corvid::TenantContext.current_tenant_identifier = TENANT_B
    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.populate!(referral) }
    assert_empty @fake.calls
  ensure
    Corvid::TenantContext.reset!
  end

  # -- verify_item! / approve! / check_payer_eligibility! --------------------

  test "verify_item! raises CrossTenantAccessError with zero writes on cross-tenant referral" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral_with_checklist(facility: FACILITY_A)
    end

    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_B, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) do
      service.verify_item!(referral, :clinical_necessity_documented, source: "staff")
    end
    refute referral.eligibility_checklist.reload.clinical_necessity_documented
    assert_empty @fake.calls
  end

  test "approve! raises CrossTenantAccessError with zero writes on cross-tenant referral" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral_with_checklist(facility: FACILITY_A)
    end

    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_B, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) do
      service.approve!(referral, by: "pr_scope_001")
    end
    refute referral.eligibility_checklist.reload.management_approved
    assert_empty @fake.calls
  end

  test "check_payer_eligibility! raises CrossTenantAccessError with zero adapter calls" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral_with_checklist(facility: FACILITY_A)
    end

    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_B, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) { service.check_payer_eligibility!(referral) }
    refute referral.eligibility_checklist.reload.insurance_verified
    assert_empty @fake.calls
  end

  # -- class shims -----------------------------------------------------------

  test "class populate! derives tenant from referral without ambient TenantContext" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end

    Corvid::TenantContext.reset!
    Corvid::EligibilityChecklistService.populate!(referral, adapter: @fake)

    assert_includes @fake.calls.map(&:first), :verify_tribal_enrollment
  end

  test "class populate! raises MissingTenantContextError when referral tenant_identifier is blank" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
      referral.update_column(:tenant_identifier, "")
    end

    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::EligibilityChecklistService.populate!(referral, adapter: @fake)
    end
    assert_empty @fake.calls
  end

  # -- outcome parity --------------------------------------------------------

  test "same-tenant populate! outcome matches class shim" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end

    Corvid::TenantContext.reset!
    via_instance = Corvid::EligibilityChecklistService.new(tenant: TENANT_A, adapter: @fake)
    checklist_a = via_instance.populate!(referral)

    referral_b = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral_b = build_referral(facility: FACILITY_A)
    end
    Corvid::TenantContext.reset!
    @fake.calls.clear
    checklist_b = Corvid::EligibilityChecklistService.populate!(referral_b, adapter: @fake)

    assert checklist_a.enrollment_verified
    assert checklist_b.enrollment_verified
    assert checklist_a.insurance_verified
    assert checklist_b.insurance_verified
  end

  private

  def build_referral(facility:)
    Corvid::PrcReferral.create!(
      case: Corvid::Case.create!(
        patient_identifier: "pt_#{SecureRandom.hex(3)}",
        facility_identifier: facility
      ),
      referral_identifier: "rf_#{SecureRandom.hex(4)}",
      facility_identifier: facility
    )
  end

  def build_referral_with_checklist(facility:)
    referral = build_referral(facility: facility)
    referral.create_eligibility_checklist!(
      tenant_identifier: TENANT_A,
      facility_identifier: facility
    )
    referral
  end
end
