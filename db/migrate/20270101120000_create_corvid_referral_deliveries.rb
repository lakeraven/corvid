# frozen_string_literal: true

# corvid#1275: one row per provider-notice send attempt on a PRC referral.
# Digests only: the token and the recipient address are never stored in clear.
# Checks cover channel, status, and failure_code. One pending row per
# referral and channel; token_digest is unique when present.
class CreateCorvidReferralDeliveries < ActiveRecord::Migration[8.1]
  CHANNELS = %w[email].freeze
  STATUSES = %w[pending sent failed bounced].freeze
  FAILURE_CODES = %w[
    no_contact invalid_contact contact_lookup_failed invalid_configuration
    invalid_link unsafe_reference deliveries_disabled send_error interrupted
    enqueue_failed
  ].freeze

  def change
    create_table :corvid_referral_deliveries do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.string :channel, null: false
      t.string :status, null: false
      t.string :failure_code
      t.string :message_id
      t.string :token_digest
      t.string :recipient_digest
      t.datetime :expires_at
      t.datetime :sent_at
      t.datetime :used_at
      t.datetime :bounced_at

      t.timestamps
    end

    add_index :corvid_referral_deliveries, :token_digest,
              unique: true,
              name: "idx_corvid_referral_deliveries_token_digest"
    add_index :corvid_referral_deliveries, [ :prc_referral_id, :channel ],
              unique: true,
              where: "status = 'pending'",
              name: "idx_corvid_referral_deliveries_pending"
    add_index :corvid_referral_deliveries, [ :tenant_identifier, :message_id ],
              name: "idx_corvid_referral_deliveries_tenant_message"

    add_check_constraint :corvid_referral_deliveries,
      in_list("channel", CHANNELS),
      name: "corvid_referral_deliveries_channel_check"
    add_check_constraint :corvid_referral_deliveries,
      in_list("status", STATUSES),
      name: "corvid_referral_deliveries_status_check"
    add_check_constraint :corvid_referral_deliveries,
      "failure_code IS NULL OR #{in_list('failure_code', FAILURE_CODES)}",
      name: "corvid_referral_deliveries_failure_code_check"
  end

  private

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end
end
