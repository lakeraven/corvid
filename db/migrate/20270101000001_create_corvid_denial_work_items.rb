# frozen_string_literal: true

# corvid#1302: one denial work item per tenant, claim and remittance.
# Amounts stay nullable so an unstated figure is not stored as zero.
# work_queue and outcome are required. Checks cover status, outcome, and
# the CARC/RARC shape of stored codes.
class CreateCorvidDenialWorkItems < ActiveRecord::Migration[8.1]
  STATUSES = %w[open closed].freeze
  OUTCOMES = %w[denied needs_human_review].freeze
  CODE_ELEMENT = "(?:(?:CO|PR|OA|PI|CR)-)?[A-Z]{0,2}[0-9]{1,3}"

  def change
    create_table :corvid_denial_work_items do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :claim_submission, null: false,
                    foreign_key: { to_table: :corvid_claim_submissions }
      t.string :work_queue, null: false
      t.string :outcome, null: false
      t.string :status, default: "open", null: false
      t.string :adjustment_codes, array: true, default: [], null: false
      t.bigint :billed_amount_cents
      t.bigint :paid_amount_cents
      t.bigint :adjustment_amount_cents
      t.bigint :patient_responsibility_cents
      t.string :currency_iso, null: false, limit: 3
      t.string :remittance_digest, null: false
      t.string :assigned_to_identifier

      t.timestamps
    end

    add_index :corvid_denial_work_items,
              [ :tenant_identifier, :claim_submission_id, :remittance_digest ],
              unique: true,
              name: "idx_corvid_dwi_tenant_claim_digest"
    add_index :corvid_denial_work_items,
              [ :tenant_identifier, :work_queue, :status, :created_at ],
              name: "idx_corvid_dwi_tenant_queue_status_created"

    add_check_constraint :corvid_denial_work_items,
      "status IN (#{quoted(STATUSES)})",
      name: "corvid_denial_work_items_status_check"
    add_check_constraint :corvid_denial_work_items,
      "outcome IN (#{quoted(OUTCOMES)})",
      name: "corvid_denial_work_items_outcome_check"
    add_check_constraint :corvid_denial_work_items,
      adjustment_codes_check,
      name: "corvid_denial_work_items_adjustment_codes_check"
  end

  private

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(",")
  end

  def adjustment_codes_check
    <<~SQL.squish
      array_position(adjustment_codes, NULL) IS NULL
        AND (
          COALESCE(cardinality(adjustment_codes), 0) = 0
          OR array_to_string(adjustment_codes, ',') ~ '^#{CODE_ELEMENT}(,#{CODE_ELEMENT})*$'
        )
    SQL
  end
end
