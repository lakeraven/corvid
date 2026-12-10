# frozen_string_literal: true

# One row per idempotency key for an external write (corvid#231).
# A pending row means the external outcome is unknown, never that the
# write succeeded. Callers insert the pending row and treat a unique
# conflict as the existing claim, rather than read-then-write. The
# table stores no patient identifier. Deleting the referral nullifies
# prc_referral_id so the row, and the key it claims, stay. The key is
# 1..255 printable ASCII characters, the same rule as the model.
class CreateCorvidSyncOperations < ActiveRecord::Migration[8.1]
  def change
    create_table :corvid_sync_operations do |t|
      t.string :tenant_identifier, null: false
      t.string :operation, null: false
      t.string :idempotency_key, null: false
      t.string :request_digest, null: false
      t.string :state, null: false, default: "pending"
      t.string :result_identifier
      t.references :prc_referral,
                   foreign_key: { to_table: :corvid_prc_referrals, on_delete: :nullify }
      t.datetime :completed_at

      t.timestamps
    end

    add_index :corvid_sync_operations,
              [ :tenant_identifier, :operation, :idempotency_key ],
              unique: true,
              name: "idx_corvid_sync_operations_tenant_op_key"

    add_check_constraint :corvid_sync_operations,
      "state IN ('pending','completed')",
      name: "corvid_sync_operations_state_check"
    add_check_constraint :corvid_sync_operations,
      "btrim(idempotency_key) <> ''",
      name: "corvid_sync_operations_idempotency_key_present_check"
    add_check_constraint :corvid_sync_operations,
      "idempotency_key ~ '^[!-~]{1,255}$'",
      name: "corvid_sync_operations_idempotency_key_format_check"
    add_check_constraint :corvid_sync_operations,
      "state <> 'completed' OR (result_identifier IS NOT NULL AND completed_at IS NOT NULL)",
      name: "corvid_sync_operations_completed_fields_check"
  end
end
