# frozen_string_literal: true

# corvid#391: durable outbox for EHR referral status sync. One row per
# referral and terminal status. The committed transition writes the row;
# Corvid::ReferralStatusSyncJob performs the remote write.
class CreateCorvidReferralStatusSyncs < ActiveRecord::Migration[8.1]
  TARGET_STATUSES = %w[authorized denied deferred].freeze
  CHS_STATUSES = %w[A D P].freeze
  STATES = %w[pending synced superseded dead_lettered].freeze

  def change
    create_status_syncs_table
    add_status_sync_indexes
    add_status_sync_checks
  end

  private

  def create_status_syncs_table
    create_table :corvid_referral_status_syncs do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.string :referral_identifier, null: false
      t.string :target_status, null: false
      t.string :chs_approval_status, null: false
      t.string :idempotency_key, null: false
      t.string :state, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.string :last_error_class
      t.datetime :synced_at
      t.datetime :dead_lettered_at

      t.timestamps
    end
  end

  def add_status_sync_indexes
    add_index :corvid_referral_status_syncs, :idempotency_key,
              unique: true,
              name: "idx_corvid_referral_status_syncs_idempotency_key"
    add_index :corvid_referral_status_syncs, [ :tenant_identifier, :state ],
              name: "idx_corvid_referral_status_syncs_tenant_state"
  end

  def add_status_sync_checks
    add_check_constraint :corvid_referral_status_syncs,
      in_list("target_status", TARGET_STATUSES),
      name: "corvid_status_syncs_target_status_check"
    add_check_constraint :corvid_referral_status_syncs,
      in_list("chs_approval_status", CHS_STATUSES),
      name: "corvid_status_syncs_chs_status_check"
    add_check_constraint :corvid_referral_status_syncs,
      in_list("state", STATES),
      name: "corvid_status_syncs_state_check"
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end
end
