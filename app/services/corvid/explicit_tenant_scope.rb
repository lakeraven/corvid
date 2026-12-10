# frozen_string_literal: true

module Corvid
  # Shared fail-closed scope for services that take an explicit tenant and
  # an optional facility. Including classes expose `tenant` and `facility`.
  # Referral methods call `guard_referral!` before any adapter call. The
  # guard checks the referral in memory and, for every referral that is not
  # a new record, reads `tenant_identifier` and `facility_identifier` from
  # the database with default scopes ignored. A destroyed referral is not a
  # new record, so its row is looked up and a missing row fails closed. A
  # blank persisted tenant, or one that differs from the service tenant or
  # the in-memory value, raises CrossTenantAccessError. Facility is not a
  # tenant boundary: it is checked only when the service was built with a
  # facility. Then `guard_referral!` refuses an in-memory facility that
  # differs, and a blank persisted facility or one that differs from the
  # service facility is refused the same way. When the service has no
  # facility, the in-memory facility is not compared to the persisted one.
  # `guard_ambient_tenant!` refuses a conflicting ambient tenant; referral
  # guards and the budget reads both call it. Callers then use
  # `with_service_tenant` so model default scopes use that tenant. A blank
  # tenant is refused here and is never filled from TenantContext. A blank
  # facility is stored as nil.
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

      guard_persisted_referral!(referral) unless referral.new_record?
      guard_ambient_tenant!
    end

    # Present and different is a conflict. Unset, or already this service's
    # tenant (including a nested with_service_tenant), is not.
    def guard_ambient_tenant!
      ambient = TenantContext.current_tenant_identifier
      return unless ambient.present? && ambient != tenant

      raise CrossTenantAccessError, "ambient tenant does not match service tenant"
    end

    def guard_persisted_referral!(referral)
      persisted = referral.class.unscoped.where(id: referral.id).pick(:tenant_identifier, :facility_identifier)
      # Absence is not a match. A deleted row must not pass on in-memory values.
      raise CrossTenantAccessError, "persisted referral row is missing" if persisted.nil?

      persisted_tenant, persisted_facility = persisted
      guard_persisted_tenant!(referral, persisted_tenant)
      guard_persisted_facility!(persisted_facility)
    end

    def guard_persisted_tenant!(referral, persisted_tenant)
      same_service = persisted_tenant.present? && persisted_tenant == tenant
      same_memory = persisted_tenant == referral.tenant_identifier
      return if same_service && same_memory

      raise CrossTenantAccessError, "referral tenant does not match service tenant"
    end

    # Checked only when this service was built with a facility. In-memory and
    # persisted facilities are not compared to each other.
    def guard_persisted_facility!(persisted_facility)
      return unless facility

      if persisted_facility.blank? || persisted_facility != facility
        raise CrossTenantAccessError, "referral facility does not match service facility"
      end
    end

    def with_service_tenant(&block)
      TenantContext.with_tenant(tenant, &block)
    end
  end
end
