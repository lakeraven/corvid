# frozen_string_literal: true

module Corvid
  module ProviderPortal
    # Binds one persisted PRC referral to one persisted network provider.
    class Addressing
      include ExplicitTenantScope
      NOT_FOUND = "referral not found"
      attr_reader :tenant, :facility

      def self.address!(tenant:, referral:, network_provider:)
        new(tenant).address!(referral, network_provider)
      end

      def initialize(tenant)
        raise MissingTenantContextError, "tenant is required" if tenant.blank?

        assign_explicit_scope!(tenant: tenant, facility: nil)
      end

      def address!(referral, network_provider)
        rid = persisted_id(PrcReferral, referral)
        pid = persisted_id(NetworkProvider, network_provider)
        raise NotFound, NOT_FOUND unless rid && pid

        guard_ambient_tenant!
        with_service_tenant { insert!(rid, pid) }
      end

      private

      def persisted_id(klass, record)
        return if record.nil? || !record.is_a?(klass) || record.new_record? || record.id.nil?

        id, persisted_tenant = klass.unscoped.where(id: record.id).pick(:id, :tenant_identifier)
        id if persisted_tenant.present? && persisted_tenant == tenant
      end

      def insert!(rid, pid)
        raise Refused, "referral already addressed" if ReferralAddress.unscoped.exists?(prc_referral_id: rid)

        ReferralAddress.transaction(requires_new: true) do
          ReferralAddress.create!(tenant_identifier: tenant, prc_referral_id: rid, network_provider_id: pid)
        end
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
        raise Refused, "referral already addressed"
      end
    end
  end
end
