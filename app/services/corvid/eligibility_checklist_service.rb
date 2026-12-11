# frozen_string_literal: true

module Corvid
  # Populates and updates a PRC eligibility checklist. `tenant:` is required
  # and a blank value raises MissingTenantContextError; TenantContext is
  # never read to fill one in. `facility:` is optional and a blank value is
  # stored as nil. The adapter is injected (`adapter:`, default
  # `Corvid.adapter`). `#populate!`, `#verify_item!`, `#approve!`, and
  # `#check_payer_eligibility!` raise CrossTenantAccessError before any
  # adapter call when the referral tenant is blank or different, when this
  # service has a facility and the referral facility does not match, when a
  # referral that is not a new record is missing its persisted row (a
  # destroyed referral is refused) or the persisted tenant disagrees with
  # the service or the in-memory value, or when the ambient tenant
  # conflicts, then run inside TenantContext.with_tenant so model scopes use
  # this service's tenant. Facility is checked only when the service is
  # scoped to a facility. `#populate!` on RecordNotUnique reloads, re-runs
  # the guard, and retries once, still inside that tenant; a second
  # RecordNotUnique propagates. Class methods are tenant-scoped only: they
  # pass the referral's tenant and `facility: nil`.
  class EligibilityChecklistService
    include ExplicitTenantScope

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil, adapter: Corvid.adapter)
      assign_explicit_scope!(tenant: tenant, facility: facility)
      @adapter = adapter
    end

    # Auto-populate a checklist from the enrollment adapter. Creates
    # the checklist if it doesn't exist. Returns the checklist.
    def populate!(referral)
      guard_referral!(referral)
      with_service_tenant { populate_checklist!(referral) }
    end

    # Manually verify a single checklist item.
    def verify_item!(referral, item, source: nil, by: nil)
      guard_referral!(referral)
      with_service_tenant do
        checklist = referral.eligibility_checklist
        raise ArgumentError, "No eligibility checklist for referral #{referral.referral_identifier}" unless checklist

        checklist.verify_item!(item, source: source, by: by)
      end
    end

    # Record management approval on the checklist.
    def approve!(referral, by:)
      guard_referral!(referral)
      with_service_tenant do
        checklist = referral.eligibility_checklist
        raise ArgumentError, "No eligibility checklist for referral #{referral.referral_identifier}" unless checklist

        checklist.verify_item!(:management_approved, by: by)
      end
    end

    # Staff-triggered payer eligibility check. Calls get_coverages
    # (which may hit a 270/271 clearinghouse — cost-bearing).
    # Only called on demand, not during auto-populate.
    def check_payer_eligibility!(referral)
      guard_referral!(referral)
      with_service_tenant { check_payer_eligibility_within_tenant!(referral) }
    end

    # Class-method shims. Each is tenant-scoped only: it builds from the
    # referral's tenant with `facility: nil`, so a blank referral tenant
    # raises MissingTenantContextError from the constructor.
    class << self
      def populate!(referral, adapter: Corvid.adapter)
        new(
          tenant: referral.tenant_identifier,
          facility: nil,
          adapter: adapter
        ).populate!(referral)
      end

      def verify_item!(referral, item, source: nil, by: nil, adapter: Corvid.adapter)
        new(
          tenant: referral.tenant_identifier,
          facility: nil,
          adapter: adapter
        ).verify_item!(referral, item, source: source, by: by)
      end

      def approve!(referral, by:, adapter: Corvid.adapter)
        new(
          tenant: referral.tenant_identifier,
          facility: nil,
          adapter: adapter
        ).approve!(referral, by: by)
      end

      def check_payer_eligibility!(referral, adapter: Corvid.adapter)
        new(
          tenant: referral.tenant_identifier,
          facility: nil,
          adapter: adapter
        ).check_payer_eligibility!(referral)
      end
    end

    private

    # A concurrent create raises RecordNotUnique. Reload, re-run the guard,
    # and try once more, still inside with_service_tenant. The second
    # RecordNotUnique is not rescued.
    def populate_checklist!(referral)
      fill_checklist!(referral)
    rescue ActiveRecord::RecordNotUnique
      referral.reload
      guard_referral!(referral)
      fill_checklist!(referral)
    end

    def fill_checklist!(referral)
      checklist = referral.eligibility_checklist ||
        referral.create_eligibility_checklist!(
          tenant_identifier: referral.tenant_identifier,
          facility_identifier: referral.facility_identifier
        )

      patient_id = referral.case.patient_identifier
      adapter_name = @adapter.class.name.demodulize.underscore.sub(/_adapter$/, "")

      populate_enrollment!(checklist, patient_id, adapter_name)
      populate_identity!(checklist, patient_id, adapter_name)
      populate_residency!(checklist, patient_id, adapter_name)
      populate_insurance!(checklist, patient_id, adapter_name)

      checklist.reload
    end

    def check_payer_eligibility_within_tenant!(referral)
      checklist = referral.eligibility_checklist
      raise ArgumentError, "No eligibility checklist for referral #{referral.referral_identifier}" unless checklist
      return if checklist.insurance_verified

      patient_id = referral.case.patient_identifier
      coverages = @adapter.get_coverages(patient_id)
      return unless coverages.is_a?(Array) && coverages.any?

      checklist.verify_item!(:insurance_verified, source: "eligibility_check")
    end

    def populate_enrollment!(checklist, patient_id, source)
      return if checklist.enrollment_verified

      result = @adapter.verify_tribal_enrollment(patient_id)
      # Nil / non-hash responses are a lookup miss. Only enrolled exactly
      # true with confidence exactly :verified may check the item.
      return unless result.is_a?(Hash) && result[:enrolled] == true && result[:confidence] == :verified

      checklist.verify_item!(:enrollment_verified, source: source)
    end

    def populate_identity!(checklist, patient_id, source)
      return if checklist.identity_verified

      result = @adapter.verify_identity_documents(patient_id)
      return unless result.is_a?(Hash) && (result[:ssn_present] || result[:dob_present])

      checklist.verify_item!(:identity_verified, source: source)
    end

    def populate_residency!(checklist, patient_id, source)
      return if checklist.residency_verified

      result = @adapter.verify_residency(patient_id)
      return unless result.is_a?(Hash) && result[:on_reservation]

      checklist.verify_item!(:residency_verified, source: source)
    end

    def populate_insurance!(checklist, patient_id, source)
      return if checklist.insurance_verified

      coverages = @adapter.get_coverages(patient_id)
      return unless coverages.is_a?(Array) && coverages.any?

      checklist.verify_item!(:insurance_verified, source: source)
    end
  end
end
