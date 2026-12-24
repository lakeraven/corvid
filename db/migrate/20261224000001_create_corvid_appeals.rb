# frozen_string_literal: true

# corvid#487: reconsideration and appeals on denied PRC referrals. One
# append-only row per requested level (at most one per level per referral)
# and at most one append-only decision per appeal. Grounds live in the vault;
# only the token is stored here.
class CreateCorvidAppeals < ActiveRecord::Migration[8.1]
  LEVELS = %w[reconsideration area_appeal director_appeal].freeze
  OUTCOMES = %w[affirmed reversed].freeze

  def change
    create_table :corvid_appeals do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false, index: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.string :level, null: false
      t.date :received_on, null: false
      t.date :prior_notice_received_on
      t.boolean :new_information, null: false, default: false
      t.string :grounds_token
      t.string :recorded_by_identifier, null: false
      t.datetime :created_at, null: false
    end

    add_index :corvid_appeals, [ :prc_referral_id, :level ], unique: true,
              name: "idx_corvid_appeals_referral_level"
    add_index :corvid_appeals, [ :tenant_identifier, :prc_referral_id ],
              name: "idx_corvid_appeals_tenant_referral"

    add_check_constraint :corvid_appeals,
      "level IN (#{LEVELS.map { |s| "'#{s}'" }.join(',')})",
      name: "corvid_appeals_level_check"
    add_check_constraint :corvid_appeals,
      "btrim(recorded_by_identifier) <> ''",
      name: "corvid_appeals_recorded_by_present_check"
    add_check_constraint :corvid_appeals,
      "prior_notice_received_on IS NULL OR prior_notice_received_on <= received_on",
      name: "corvid_appeals_prior_notice_before_received_check"

    create_table :corvid_appeal_decisions do |t|
      t.string :tenant_identifier, null: false
      t.references :appeal, null: false, index: { unique: true },
                    foreign_key: { to_table: :corvid_appeals }
      t.string :outcome, null: false
      t.date :decided_on, null: false
      t.string :decided_by_identifier, null: false
      t.text :notice_text, null: false
      t.datetime :created_at, null: false
    end

    add_check_constraint :corvid_appeal_decisions,
      "outcome IN (#{OUTCOMES.map { |s| "'#{s}'" }.join(',')})",
      name: "corvid_appeal_decisions_outcome_check"
    add_check_constraint :corvid_appeal_decisions,
      "btrim(decided_by_identifier) <> ''",
      name: "corvid_appeal_decisions_decided_by_present_check"
  end
end
