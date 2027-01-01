# frozen_string_literal: true

# corvid#1274: address a PRC referral to one receiving provider, and record
# that organisation's portal actions. Codes and vault tokens only.
class CreateCorvidProviderPortal < ActiveRecord::Migration[8.1]
  ACTIONS = %w[view accept decline appointment seen attach].freeze
  ITEM_KINDS = %w[consult_note discharge_summary].freeze
  VAULT_TOKEN_PATTERN = "^[a-z]{2,4}_[A-Za-z0-9-]{1,128}$"

  def change
    create_table :corvid_referral_addresses do |t|
      t.string :tenant_identifier, null: false
      t.references :prc_referral, null: false, index: { unique: true },
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.references :network_provider, null: false, foreign_key: { to_table: :corvid_network_providers }
      t.timestamps
    end
    add_index :corvid_referral_addresses, [ :tenant_identifier, :network_provider_id ],
              name: "idx_corvid_referral_addresses_tenant_provider"

    create_table :corvid_provider_portal_events do |t|
      t.string :tenant_identifier, null: false
      t.references :network_provider, null: false, foreign_key: { to_table: :corvid_network_providers }
      t.references :prc_referral, null: false, foreign_key: { to_table: :corvid_prc_referrals }
      t.string :user_identifier, null: false
      t.string :action, null: false
      t.date :occurred_on
      t.string :item_kind
      t.string :document_token
      t.string :reason_token
      t.datetime :created_at, null: false
    end
    add_index :corvid_provider_portal_events, [ :tenant_identifier, :network_provider_id, :prc_referral_id ],
              name: "idx_corvid_provider_portal_events_tenant_provider_referral"

    quoted = ->(list) { list.map { |s| "'#{s}'" }.join(",") }
    add_check_constraint :corvid_provider_portal_events, "action IN (#{quoted.call(ACTIONS)})",
                         name: "corvid_provider_portal_events_action_check"
    add_check_constraint :corvid_provider_portal_events, "item_kind IS NULL OR item_kind IN (#{quoted.call(ITEM_KINDS)})",
                         name: "corvid_provider_portal_events_item_kind_check"
    add_check_constraint :corvid_provider_portal_events,
                         "document_token IS NULL OR document_token ~ '#{VAULT_TOKEN_PATTERN}'",
                         name: "corvid_provider_portal_events_document_token_shape_check"
    add_check_constraint :corvid_provider_portal_events,
                         "reason_token IS NULL OR reason_token ~ '#{VAULT_TOKEN_PATTERN}'",
                         name: "corvid_provider_portal_events_reason_token_shape_check"
  end
end
