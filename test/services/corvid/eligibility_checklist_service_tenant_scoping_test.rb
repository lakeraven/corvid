# frozen_string_literal: true

require "test_helper"
require "timeout"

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

  class RaisingEnrollmentAdapter < RecordingAdapter
    def verify_tribal_enrollment(_patient_id)
      raise RuntimeError, "adapter enrollment lookup failed"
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

  test "populate! raises CrossTenantAccessError when persisted tenant differs from in-memory tenant" do
    referral = persisted_referral_with_unsaved_tenant(
      persisted_tenant: TENANT_A, unsaved_tenant: TENANT_B, facility: FACILITY_A
    )
    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_B, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) do
      Timeout.timeout(5) { service.populate!(referral) }
    end

    assert_empty @fake.calls
    assert_equal 0, Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: referral.id).count
  end

  test "class populate! raises CrossTenantAccessError when persisted tenant differs from in-memory tenant" do
    referral = persisted_referral_with_unsaved_tenant(
      persisted_tenant: TENANT_A, unsaved_tenant: TENANT_B, facility: FACILITY_A
    )

    assert_raises(Corvid::CrossTenantAccessError) do
      Timeout.timeout(5) { Corvid::EligibilityChecklistService.populate!(referral, adapter: @fake) }
    end

    assert_empty @fake.calls
    assert_equal 0, Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: referral.id).count
  end

  test "populate! raises CrossTenantAccessError when persisted facility differs from in-memory facility" do
    referral = persisted_referral_with_unsaved_facility(
      tenant: TENANT_A, persisted_facility: FACILITY_A, unsaved_facility: FACILITY_B
    )
    service = Corvid::EligibilityChecklistService.new(
      tenant: TENANT_A, facility: FACILITY_B, adapter: @fake
    )

    assert_raises(Corvid::CrossTenantAccessError) do
      Timeout.timeout(5) { service.populate!(referral) }
    end

    assert_empty @fake.calls
    assert_equal 0, Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: referral.id).count
  end

  test "class populate! populates when in-memory facility differs from persisted and no ambient tenant" do
    referral = persisted_referral_with_unsaved_facility(
      tenant: TENANT_A, persisted_facility: FACILITY_A, unsaved_facility: FACILITY_B
    )
    Corvid::TenantContext.reset!
    before = Corvid::EligibilityChecklist.unscoped.count

    checklist = Timeout.timeout(5) do
      Corvid::EligibilityChecklistService.populate!(referral, adapter: @fake)
    end

    assert checklist.persisted?
    assert_equal before + 1, Corvid::EligibilityChecklist.unscoped.count
    assert_equal 1, Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: referral.id).count
    assert_includes @fake.calls.map(&:first), :verify_tribal_enrollment
  end

  test "class populate! populates when persisted facility is null and in-memory facility is blank" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: nil)
      referral.update_column(:facility_identifier, nil)
    end
    referral.facility_identifier = ""
    Corvid::TenantContext.reset!
    before = Corvid::EligibilityChecklist.unscoped.count

    checklist = Timeout.timeout(5) do
      Corvid::EligibilityChecklistService.populate!(referral, adapter: @fake)
    end

    assert checklist.persisted?
    assert_equal before + 1, Corvid::EligibilityChecklist.unscoped.count
    assert_equal 1, Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: referral.id).count
    assert_includes @fake.calls.map(&:first), :verify_tribal_enrollment
  end

  test "populate! raises CrossTenantAccessError when the persisted referral row is missing" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end
    Corvid::TenantContext.reset!
    Corvid::ReferralStatusSync.unscoped.where(prc_referral_id: referral.id).delete_all
    Corvid::PrcReferral.unscoped.where(id: referral.id).delete_all

    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) do
      Timeout.timeout(5) { service.populate!(referral) }
    end
    assert_empty @fake.calls
  end

  test "populate! retries RecordNotUnique once and then populates the checklist" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end
    Corvid::TenantContext.reset!

    attempts = 0
    referral.define_singleton_method(:create_eligibility_checklist!) do |*args, **kwargs, &block|
      attempts += 1
      raise ActiveRecord::RecordNotUnique, "duplicate checklist" if attempts == 1

      super(*args, **kwargs, &block)
    end

    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_A, adapter: @fake)
    checklist = Timeout.timeout(5) { service.populate!(referral) }

    assert_equal 2, attempts
    assert checklist.enrollment_verified
    assert_includes @fake.calls.map(&:first), :verify_tribal_enrollment
  end

  test "populate! propagates a second RecordNotUnique" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end
    Corvid::TenantContext.reset!

    attempts = 0
    referral.define_singleton_method(:create_eligibility_checklist!) do |*, **|
      attempts += 1
      raise ActiveRecord::RecordNotUnique, "duplicate checklist"
    end

    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(ActiveRecord::RecordNotUnique) do
      Timeout.timeout(5) { service.populate!(referral) }
    end
    assert_equal 2, attempts
    assert_empty @fake.calls
    assert_equal 0, Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: referral.id).count
  end

  test "populate! RecordNotUnique retry re-runs guard and refuses when persisted tenant changed" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end
    Corvid::TenantContext.reset!

    attempts = 0
    referral.define_singleton_method(:create_eligibility_checklist!) do |*args, **kwargs, &block|
      attempts += 1
      if attempts == 1
        Corvid::PrcReferral.unscoped.where(id: referral.id).update_all(tenant_identifier: TENANT_B)
        raise ActiveRecord::RecordNotUnique, "duplicate checklist"
      end

      super(*args, **kwargs, &block)
    end

    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_A, adapter: @fake)

    assert_raises(Corvid::CrossTenantAccessError) do
      Timeout.timeout(5) { service.populate!(referral) }
    end
    assert_equal 1, attempts
    assert_empty @fake.calls
    assert_equal 0, Corvid::EligibilityChecklist.unscoped.where(prc_referral_id: referral.id).count
  end

  test "populate! restores nil ambient tenant when adapter raises after guard passes" do
    referral = nil
    Corvid::TenantContext.with_tenant(TENANT_A) do
      referral = build_referral(facility: FACILITY_A)
    end
    Corvid::TenantContext.reset!
    assert_nil Corvid::TenantContext.current_tenant_identifier

    raising = RaisingEnrollmentAdapter.new
    service = Corvid::EligibilityChecklistService.new(tenant: TENANT_A, adapter: raising)

    assert_raises(RuntimeError) do
      Timeout.timeout(5) { service.populate!(referral) }
    end
    assert_nil Corvid::TenantContext.current_tenant_identifier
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

  def persisted_referral_with_unsaved_tenant(persisted_tenant:, unsaved_tenant:, facility:)
    referral = nil
    Corvid::TenantContext.with_tenant(persisted_tenant) do
      referral = build_referral(facility: facility)
    end
    Corvid::TenantContext.reset!
    referral.tenant_identifier = unsaved_tenant
    referral
  end

  def persisted_referral_with_unsaved_facility(tenant:, persisted_facility:, unsaved_facility:)
    referral = nil
    Corvid::TenantContext.with_tenant(tenant) do
      referral = build_referral(facility: persisted_facility)
    end
    Corvid::TenantContext.reset!
    referral.facility_identifier = unsaved_facility
    referral
  end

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
