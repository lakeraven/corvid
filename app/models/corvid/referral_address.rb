# frozen_string_literal: true

module Corvid
  # One receiving organisation for a PRC referral. Append-only.
  class ReferralAddress < Corvid::ApplicationRecord
    self.table_name = "corvid_referral_addresses"
    include TenantScoped
    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    belongs_to :network_provider, class_name: "Corvid::NetworkProvider"
    validate :associations_in_same_tenant
    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    private

    def associations_in_same_tenant
      [ [ :prc_referral, prc_referral ], [ :network_provider, network_provider ] ].each do |name, record|
        next unless record && tenant_identifier

        expected = record.class.unscoped.where(id: record.id).pick(:tenant_identifier)
        errors.add(name, "must belong to the same tenant") unless expected.present? && expected == tenant_identifier
      end
    end
  end
end
