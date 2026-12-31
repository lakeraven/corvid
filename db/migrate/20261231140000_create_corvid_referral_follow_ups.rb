# frozen_string_literal: true

# corvid#1202: one row per staff-recorded follow-up on a PRC referral,
# holding codes only (channel, outcome, optional appointment date and
# barrier codes) plus a vault token for any barrier note. Rows are
# append-only. Recording a follow-up never changes the referral's status
# or fulfilment: PrcReferral has no guarded transition to a scheduled
# state yet. Database checks cover channel, outcome, the barrier-code
# subset, a present confirmer, and the shape of the confirmer and (when
# not null) facility identifier and barrier-note vault token.
class CreateCorvidReferralFollowUps < ActiveRecord::Migration[8.1]
  CHANNELS = %w[staff_call outreach_app portal].freeze
  OUTCOMES = %w[reached not_reached declined].freeze
  BARRIER_CODES = %w[transport cost unaware other].freeze
  # Corvid::ReferralFollowUp::IDENTIFIER and VAULT_TOKEN. Outside
  # newline-sensitive mode Postgres anchors ^ and $ only at the ends of the
  # whole string, as \A and \z do in Ruby.
  IDENTIFIER_PATTERN = "^[A-Za-z0-9._-]{1,64}$"
  VAULT_TOKEN_PATTERN = "^[a-z]{2,4}_[A-Za-z0-9-]{1,128}$"

  def change
    create_table :corvid_referral_follow_ups do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.date :contacted_on, null: false
      t.string :channel, null: false
      t.string :outcome, null: false
      t.date :appointment_on
      t.string :barrier_codes, array: true, default: [], null: false
      t.string :barrier_note_token
      t.string :confirmed_by_identifier, null: false

      t.timestamps
    end

    add_index :corvid_referral_follow_ups,
              [ :tenant_identifier, :prc_referral_id ],
              name: "idx_corvid_referral_follow_ups_tenant_referral"

    add_check_constraint :corvid_referral_follow_ups,
      "channel IN (#{CHANNELS.map { |s| "'#{s}'" }.join(',')})",
      name: "corvid_referral_follow_ups_channel_check"
    add_check_constraint :corvid_referral_follow_ups,
      "outcome IN (#{OUTCOMES.map { |s| "'#{s}'" }.join(',')})",
      name: "corvid_referral_follow_ups_outcome_check"
    add_check_constraint :corvid_referral_follow_ups,
      barrier_codes_check,
      name: "corvid_referral_follow_ups_barrier_codes_check"
    add_check_constraint :corvid_referral_follow_ups,
      "btrim(confirmed_by_identifier) <> ''",
      name: "corvid_referral_follow_ups_confirmed_by_present_check"
    add_check_constraint :corvid_referral_follow_ups,
      "confirmed_by_identifier ~ '#{IDENTIFIER_PATTERN}'",
      name: "corvid_referral_follow_ups_confirmed_by_shape_check"
    add_check_constraint :corvid_referral_follow_ups,
      "facility_identifier IS NULL OR facility_identifier ~ '#{IDENTIFIER_PATTERN}'",
      name: "corvid_referral_follow_ups_facility_shape_check"
    add_check_constraint :corvid_referral_follow_ups,
      "barrier_note_token IS NULL OR barrier_note_token ~ '#{VAULT_TOKEN_PATTERN}'",
      name: "corvid_referral_follow_ups_barrier_note_token_shape_check"
  end

  private

  def barrier_codes_check
    quoted = BARRIER_CODES.map { |value| connection.quote(value) }.join(",")
    <<~SQL.squish
      barrier_codes <@ ARRAY[#{quoted}]::varchar[]
        AND array_position(barrier_codes, NULL) IS NULL
    SQL
  end
end
