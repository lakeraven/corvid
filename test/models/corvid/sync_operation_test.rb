# frozen_string_literal: true

require "test_helper"

class Corvid::SyncOperationTest < ActiveSupport::TestCase
  TENANT = "tnt_idem"

  test "table has no patient identifier column" do
    refute_includes Corvid::SyncOperation.column_names, "patient_identifier"
  end

  test "unique index rejects duplicate tenant operation and idempotency_key" do
    with_tenant(TENANT) do
      Corvid::SyncOperation.create!(
        operation: "pas_submit",
        idempotency_key: "idem-uuid-first",
        state: "pending",
        request_digest: "digest-a"
      )
      duplicate = Corvid::SyncOperation.new(
        operation: "pas_submit",
        idempotency_key: "idem-uuid-first",
        state: "completed",
        request_digest: "digest-b",
        result_identifier: "rf_idem_dup",
        completed_at: Time.current
      )

      assert_raises(ActiveRecord::RecordNotUnique) { duplicate.save!(validate: false) }
    end
  end
end
