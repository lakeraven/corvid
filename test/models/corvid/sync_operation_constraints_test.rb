# frozen_string_literal: true

require "test_helper"

class Corvid::SyncOperationConstraintsTest < ActiveSupport::TestCase
  TENANT = "tnt_idem"

  test "a validated completed row requires result_identifier and completed_at" do
    with_tenant(TENANT) do
      row = Corvid::SyncOperation.new(
        operation: "pas_submit",
        idempotency_key: "idem-completed-missing",
        state: "completed",
        request_digest: "digest-completed"
      )

      assert_not row.valid?
      assert_predicate row.errors[:result_identifier], :any?
      assert_predicate row.errors[:completed_at], :any?
    end
  end

  test "a pending row does not require a result or completion time" do
    with_tenant(TENANT) do
      row = Corvid::SyncOperation.new(
        operation: "pas_submit",
        idempotency_key: "idem-pending-ok",
        state: "pending",
        request_digest: "digest-pending"
      )

      assert_predicate row, :valid?
    end
  end

  test "database rejects a completed row without completed_at" do
    with_tenant(TENANT) do
      assert_check_violation(
        operation: "pas_submit",
        idempotency_key: "idem-check-completed",
        request_digest: "digest-check",
        state: "completed",
        result_identifier: "rf_check"
      )
    end
  end

  test "database rejects a blank idempotency key" do
    with_tenant(TENANT) do
      assert_check_violation(
        operation: "pas_submit",
        idempotency_key: "   ",
        request_digest: "digest-blank",
        state: "pending"
      )
    end
  end

  test "database rejects a state outside pending and completed" do
    with_tenant(TENANT) do
      assert_check_violation(
        operation: "pas_submit",
        idempotency_key: "idem-check-state",
        request_digest: "digest-state",
        state: "nope"
      )
    end
  end

  private

  def assert_check_violation(attributes)
    assert_raises(ActiveRecord::CheckViolation) do
      Corvid::SyncOperation.transaction(requires_new: true) do
        insert_sync(attributes)
      end
    end
  end

  def insert_sync(attributes)
    connection = Corvid::SyncOperation.connection
    row = attributes.merge(tenant_identifier: TENANT)
    columns = row.keys
    values = row.values.map { |value| connection.quote(value) }
    connection.execute(<<~SQL)
      INSERT INTO corvid_sync_operations (#{columns.join(", ")}, created_at, updated_at)
      VALUES (#{values.join(", ")}, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
    SQL
  end
end
