# frozen_string_literal: true

module Corvid
  # Report only: never decides eligibility. The host renders these hashes.
  # Output has no PHI. adapter_status makes no adapter call, so last_error
  # is nil. A present adapter without check_eligibility_detailed is
  # configured: false there and outcome "not_configured" on the demo check;
  # neither method calls it. A responding adapter's status is "unknown",
  # never "ok". One that only inherits Base's stub still responds, so
  # adapter_status reports configured: true and status "unknown" (it cannot
  # be confirmed without a call). The demo calls that stub and reports
  # outcome "error".
  class EligibilityDashboardService
    DEMO_PATIENT_IDENTIFIER = "pt-seed-001"
    DEMO_PAYER_IDENTIFIER = "MOCK_PAYER"
    RECENT_CHECKS_MAX_LIMIT = 100

    class NonSyntheticPatientError < ArgumentError; end

    class << self
      def adapter_status(tenant:)
        require_explicit_tenant!(tenant)
        adapter = Corvid.edi_adapter
        configured = adapter_configured?(adapter)
        {
          tenant: tenant,
          adapter_class: adapter_class_name(adapter),
          configured: configured,
          status: configured ? "unknown" : "not_configured",
          last_error: nil
        }
      end

      def recent_eligibility_checks(tenant:, limit: 20)
        require_explicit_tenant!(tenant)
        require_recent_limit!(limit)
        # Rows arrive with the audit log (#56). Never fabricate rows.
        {
          tenant: tenant,
          available: false,
          reason: "audit log not available",
          checks: []
        }
      end

      def demo_eligibility_check(tenant:, patient_identifier:)
        require_explicit_tenant!(tenant)
        require_synthetic_patient!(patient_identifier)
        demo_check_with_adapter(tenant)
      end

      private

      # Blank is a missing tenant. Never substitute TenantContext.
      def require_explicit_tenant!(tenant)
        raise MissingTenantContextError, "tenant is required" if tenant.blank?

        ambient = TenantContext.current_tenant_identifier
        return if ambient.blank? || ambient == tenant

        raise CrossTenantAccessError, "ambient tenant does not match service tenant"
      end

      def require_recent_limit!(limit)
        return if limit.is_a?(Integer) && limit.between?(1, RECENT_CHECKS_MAX_LIMIT)

        raise ArgumentError, "limit must be an Integer from 1 to #{RECENT_CHECKS_MAX_LIMIT}"
      end

      def require_synthetic_patient!(patient_identifier)
        return if patient_identifier == DEMO_PATIENT_IDENTIFIER

        # Do not echo the supplied identifier.
        raise NonSyntheticPatientError, "patient identifier must be the synthetic demo patient"
      end

      def adapter_configured?(adapter)
        return false if adapter.nil?

        adapter.respond_to?(:check_eligibility_detailed)
      end

      # Class#name is nil for an anonymous class. Do not inspect or to_s the adapter.
      def adapter_class_name(adapter)
        return if adapter.nil?

        adapter.class.name
      end

      def demo_check_with_adapter(tenant)
        adapter = Corvid.edi_adapter
        adapter_class = adapter_class_name(adapter)
        return unconfigured_demo(tenant, adapter_class) unless adapter_configured?(adapter)

        result, error = invoke_detailed_eligibility(adapter, tenant)
        return errored_demo(tenant, adapter_class, error) if error

        confirmed_demo(tenant, adapter_class, result)
      end

      # Lookup and respond_to?/class-name checks stay in the caller, outside
      # this rescue, so a broken configuration propagates. NotImplementedError
      # is a ScriptError, not a StandardError; Base's stub raises it.
      def invoke_detailed_eligibility(adapter, tenant)
        error = nil
        result = TenantContext.with_tenant(tenant) do
          adapter.check_eligibility_detailed(DEMO_PATIENT_IDENTIFIER, DEMO_PAYER_IDENTIFIER)
        rescue NotImplementedError, StandardError => e
          error = e
          nil
        end
        [ result, error ]
      end

      def unconfigured_demo(tenant, adapter_class)
        demo_payload(tenant, adapter_class, outcome: "not_configured", eligible: nil, error: nil)
      end

      # An adapter false does not distinguish "determined no" from "could not
      # determine", so only an exact true is eligible. Anything else is not confirmed.
      def confirmed_demo(tenant, adapter_class, result)
        if result.is_a?(Hash) && result[:eligible] == true
          demo_payload(tenant, adapter_class, outcome: "eligible", eligible: true, error: nil)
        else
          demo_payload(tenant, adapter_class, outcome: "not_confirmed", eligible: nil, error: nil)
        end
      end

      def errored_demo(tenant, adapter_class, error)
        demo_payload(
          tenant,
          adapter_class,
          outcome: "error",
          eligible: nil,
          error: {
            class: reported_error_class(error),
            message: sanitized_error_message(error)
          }
        )
      end

      def demo_payload(tenant, adapter_class, outcome:, eligible:, error:)
        {
          tenant: tenant,
          patient_identifier: DEMO_PATIENT_IDENTIFIER,
          adapter_class: adapter_class,
          outcome: outcome,
          eligible: eligible,
          error: error
        }
      end

      # Class#name is the full name, and nil for an anonymous class.
      def reported_error_class(error)
        error.class.name
      end

      def sanitized_error_message(error)
        sanitized = Corvid.sanitize_phi(error.message)
        return sanitized if sanitized.is_a?(String)

        "[REDACTED]"
      rescue NotImplementedError, StandardError
        "[REDACTED]"
      end
    end
  end
end
