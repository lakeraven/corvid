# frozen_string_literal: true

# corvid#976: one row per attempt to reach a client about a PRC referral,
# holding codes only (channel, outcome, optional appointment date, the
# confirming staff identifier). Rows are append-only; a correction is a new
# row naming the attempt it corrects, and the unique index on
# corrects_attempt_id lets an attempt be corrected at most once, so
# corrections form a single chain. Recording an attempt never changes the
# referral's status or fulfilment.
class CreateCorvidReferralContactAttempts < ActiveRecord::Migration[8.1]
  CHANNELS = %w[phone text mail in_person outreach_app portal].freeze
  OUTCOMES = %w[reached reached_declined not_reached wrong_number].freeze

  def change
    create_table :corvid_referral_contact_attempts do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.datetime :attempted_at, null: false
      t.string :channel, null: false
      t.string :outcome, null: false
      t.date :appointment_on
      t.string :confirmed_by_identifier, null: false
      t.references :corrects_attempt, index: { unique: true },
                    foreign_key: { to_table: :corvid_referral_contact_attempts }

      t.timestamps
    end

    add_index :corvid_referral_contact_attempts,
              [ :tenant_identifier, :prc_referral_id ],
              name: "idx_corvid_contact_attempts_tenant_referral"
    add_index :corvid_referral_contact_attempts,
              [ :prc_referral_id, :attempted_at ],
              name: "idx_corvid_contact_attempts_referral_attempted_at"

    add_check_constraint :corvid_referral_contact_attempts,
      "channel IN (#{CHANNELS.map { |s| "'#{s}'" }.join(',')})",
      name: "corvid_contact_attempts_channel_check"
    add_check_constraint :corvid_referral_contact_attempts,
      "outcome IN (#{OUTCOMES.map { |s| "'#{s}'" }.join(',')})",
      name: "corvid_contact_attempts_outcome_check"
    add_check_constraint :corvid_referral_contact_attempts,
      "btrim(confirmed_by_identifier) <> ''",
      name: "corvid_contact_attempts_confirmed_by_present_check"
  end
end
