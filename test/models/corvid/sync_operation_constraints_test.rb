# frozen_string_literal: true

require "test_helper"

class Corvid::SyncOperationConstraintsTest < ActiveSupport::TestCase
  TENANT = "tnt_idem"
  KEY_ERROR = "must be 1 to 255 printable ASCII characters"
  UUID_KEY = "550e8400-e29b-41d4-a716-446655440000"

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

  test "an idempotency key must be 1 to 255 printable ASCII characters" do
    with_tenant(TENANT) do
      assert_key_invalid("\u00A0")
      assert_key_invalid("m" * 256)

      assert_key_valid("m" * 255)
      assert_key_valid(UUID_KEY)

      invalid_utf8 = "\xff".b.force_encoding(Encoding::UTF_8)
      refute invalid_utf8.valid_encoding?
      row = new_sync(invalid_utf8)
      assert_not row.valid?
      assert_includes row.errors[:idempotency_key], KEY_ERROR
      refute_match(/invalid byte sequence|0xff/i, row.errors.full_messages.join(" "))
    end
  end

  test "database rejects an idempotency key that is not printable ASCII" do
    with_tenant(TENANT) do
      assert_check_violation(
        operation: "pas_submit",
        idempotency_key: "\u00A0",
        request_digest: "digest-nbsp-key",
        state: "pending"
      )
    end
  end

  test "database rejects an idempotency key longer than 255 characters" do
    with_tenant(TENANT) do
      assert_check_violation(
        operation: "pas_submit",
        idempotency_key: "d" * 256,
        request_digest: "digest-long-key",
        state: "pending"
      )
    end
  end

  test "database accepts a uuid idempotency key and a 255 character key" do
    with_tenant(TENANT) do
      insert_sync(
        operation: "pas_submit",
        idempotency_key: UUID_KEY,
        request_digest: "digest-uuid-key",
        state: "pending"
      )
      insert_sync(
        operation: "pas_submit",
        idempotency_key: "n" * 255,
        request_digest: "digest-255-key",
        state: "pending"
      )

      assert Corvid::SyncOperation.exists?(idempotency_key: UUID_KEY)
      assert Corvid::SyncOperation.exists?(idempotency_key: "n" * 255)
    end
  end

  test "tenant identifier is defaulted on validation and not when validation is skipped" do
    before_save = Corvid::SyncOperation._save_callbacks.select { |callback|
      callback.kind == :before
    }.map(&:filter)
    assert_not_includes before_save, :default_tenant_identifier_from_context

    with_tenant(TENANT) do
      checked = new_sync("idem-validation-tenant")
      checked.tenant_identifier = nil
      assert_predicate checked, :valid?
      assert_equal TENANT, checked.tenant_identifier

      skipped = new_sync("idem-skip-validation")
      skipped.tenant_identifier = nil
      assert_raises(ActiveRecord::NotNullViolation) do
        Corvid::SyncOperation.transaction(requires_new: true) do
          skipped.save(validate: false)
        end
      end
      assert_nil skipped.tenant_identifier
      assert_equal 0, Corvid::SyncOperation.where(idempotency_key: "idem-skip-validation").count
    end
  end

  private

  def new_sync(idempotency_key)
    Corvid::SyncOperation.new(
      operation: "pas_submit",
      idempotency_key: idempotency_key,
      state: "pending",
      request_digest: "digest-key-rule"
    )
  end

  def assert_key_invalid(idempotency_key)
    row = new_sync(idempotency_key)
    assert_not row.valid?
    assert_includes row.errors[:idempotency_key], KEY_ERROR
  end

  def assert_key_valid(idempotency_key)
    assert_predicate new_sync(idempotency_key), :valid?
  end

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
