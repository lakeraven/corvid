# frozen_string_literal: true

# corvid#490: deferred referrals offered for re-review when funds free up,
# and the staff outcome of each offer. Both tables are append-only; an
# offer has at most one outcome.
class CreateCorvidDeferredReviewOffers < ActiveRecord::Migration[8.1]
  def change
    create_table :corvid_deferred_review_offers do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :fund_identifier
      t.references :prc_referral, null: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.bigint :estimated_cost_cents, null: false
      t.bigint :balance_cents, null: false
      t.string :currency_iso, null: false, limit: 3, default: "USD"
      t.integer :medical_priority
      t.datetime :deferred_at
      t.string :reason
      t.datetime :offered_at, null: false
      t.timestamps
    end
    add_index :corvid_deferred_review_offers, [ :tenant_identifier, :prc_referral_id ],
              name: "idx_corvid_deferred_review_offers_tenant_referral"
    add_check_constraint :corvid_deferred_review_offers,
      "reason IS NULL OR reason = 'priority_not_recorded'",
      name: "corvid_deferred_review_offers_reason_check"

    create_table :corvid_deferred_review_outcomes do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :deferred_review_offer, null: false,
                    index: { unique: true, name: "idx_corvid_deferred_review_outcomes_offer" },
                    foreign_key: { to_table: :corvid_deferred_review_offers }
      t.string :outcome, null: false
      t.string :decided_by_identifier, null: false
      t.datetime :decided_at, null: false
      t.timestamps
    end
    add_check_constraint :corvid_deferred_review_outcomes,
      "outcome IN ('reauthorize', 'keep_deferred')",
      name: "corvid_deferred_review_outcomes_outcome_check"
  end
end
