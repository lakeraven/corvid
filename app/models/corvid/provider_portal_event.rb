# frozen_string_literal: true

module Corvid
  # One portal action by a receiving organisation. Append-only; tokens only.
  class ProviderPortalEvent < Corvid::ApplicationRecord
    self.table_name = "corvid_provider_portal_events"
    include TenantScoped
    ACTIONS = %w[view accept decline appointment seen attach].freeze
    ITEM_KINDS = %w[consult_note discharge_summary].freeze
    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    belongs_to :network_provider, class_name: "Corvid::NetworkProvider"
    validates :user_identifier, :action, presence: true
    validates :action, inclusion: { in: ACTIONS }
    validates :item_kind, inclusion: { in: ITEM_KINDS }, allow_nil: true
    validate :tokens_well_formed
    validate :associations_in_same_tenant
    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    private

    def tokens_well_formed
      %i[document_token reason_token].each do |attr|
        value = self[attr]
        errors.add(attr, "must be a vault token") unless value.nil? || ReferralFollowUp.vault_token?(value)
      end
    end

    def associations_in_same_tenant
      [ [ :prc_referral, prc_referral ], [ :network_provider, network_provider ] ].each do |name, record|
        next unless record && tenant_identifier

        expected = record.class.unscoped.where(id: record.id).pick(:tenant_identifier)
        errors.add(name, "must belong to the same tenant") unless expected.present? && expected == tenant_identifier
      end
    end
  end
end
