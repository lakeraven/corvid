# frozen_string_literal: true

module Corvid
  # Shared fail-closed scope for services that take an explicit tenant and
  # facility. Including classes expose `tenant` and `facility`. Referral
  # methods call `guard_referral!` before any adapter call or database
  # access, then `with_service_tenant` so model default scopes use that
  # tenant. A blank tenant is refused here and is never filled from
  # TenantContext. A blank facility is stored as nil.
  module ExplicitTenantScope
    private

    def assign_explicit_scope!(tenant:, facility:)
      # Blank is a missing tenant. Never substitute TenantContext.
      raise MissingTenantContextError, "tenant is required" if tenant.blank?

      @tenant = tenant
      @facility = facility.presence
    end

    def guard_referral!(referral)
      referral_tenant = referral.tenant_identifier
      if referral_tenant.blank? || referral_tenant != tenant
        raise CrossTenantAccessError, "referral tenant does not match service tenant"
      end

      if facility && referral.facility_identifier != facility
        raise CrossTenantAccessError, "referral facility does not match service facility"
      end

      ambient = TenantContext.current_tenant_identifier
      return unless ambient.present? && ambient != tenant

      raise CrossTenantAccessError, "ambient tenant does not match service tenant"
    end

    def with_service_tenant(&block)
      TenantContext.with_tenant(tenant, &block)
    end
  end
end
