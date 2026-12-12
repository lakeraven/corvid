# frozen_string_literal: true

# corvid#408: append-only parsed 271 eligibility responses. One row per
# response. A later response is a new row. response_token is a vault
# token for the 271 body; the body itself is not stored.
class CreateCorvidEligibilityResponses < ActiveRecord::Migration[8.1]
  def change
    create_eligibility_responses_table
    add_eligibility_response_index
    add_responded_at_finite_check
  end

  private

  def create_eligibility_responses_table
    create_table :corvid_eligibility_responses do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :member_identifier, null: false
      t.string :payer_identifier, null: false
      t.string :response_token, null: false
      t.datetime :responded_at, null: false

      t.timestamps
    end
  end

  def add_eligibility_response_index
    add_index :corvid_eligibility_responses,
              [ :tenant_identifier, :member_identifier, :payer_identifier, :responded_at ],
              name: "idx_corvid_elig_responses_latest"
  end

  # PostgreSQL accepts the timestamp infinity. That value is not a moment
  # in time, and Rails casts it to a Float.
  def add_responded_at_finite_check
    add_check_constraint :corvid_eligibility_responses,
      "isfinite(responded_at)",
      name: "corvid_elig_responses_responded_at_finite_check"
  end
end
