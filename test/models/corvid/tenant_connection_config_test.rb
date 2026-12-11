# frozen_string_literal: true

require "test_helper"

module Corvid
  class TenantConnectionConfigTest < ActiveSupport::TestCase
    TENANT_A = "tnt_example_a"
    FHIR_ENDPOINT = "https://fhir.example.test/r4"
    VALID_SECRET_REF = "env:CORVID_TNT_EXAMPLE_A_FHIR_TOKEN"

    EXPECTED_COLUMNS = %w[
      id tenant_identifier adapter_type endpoint secret_ref connector_identifier created_at updated_at
    ].freeze

    setup do
      TenantConnectionConfig.delete_all
    end

    teardown do
      TenantConnectionConfig.delete_all
    end

    test "ADAPTER_TYPES matches ADR 0006 Decision 4" do
      assert_equal %w[rpms_direct rpms_connector fhir mock], TenantConnectionConfig::ADAPTER_TYPES
    end

    test "column names are exactly the expected set with no secret-value column" do
      assert_equal EXPECTED_COLUMNS.sort, TenantConnectionConfig.column_names.sort
      TenantConnectionConfig.column_names.each do |name|
        refute_match(/secret(?!_ref)|password|token_value|credential/i, name)
      end
    end

    test "valid fhir config saves" do
      config = TenantConnectionConfig.create!(
        tenant_identifier: TENANT_A,
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT,
        secret_ref: VALID_SECRET_REF
      )
      assert_predicate config, :persisted?
    end

    test "tenant_identifier presence validation" do
      config = TenantConnectionConfig.new(adapter_type: "mock")
      refute config.valid?
      assert_includes config.errors[:tenant_identifier], "can't be blank"
    end

    test "tenant_identifier uniqueness validation" do
      TenantConnectionConfig.create!(
        tenant_identifier: TENANT_A,
        adapter_type: "mock"
      )
      duplicate = TenantConnectionConfig.new(
        tenant_identifier: TENANT_A,
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT,
        secret_ref: VALID_SECRET_REF
      )
      refute duplicate.valid?
      assert_includes duplicate.errors[:tenant_identifier], "has already been taken"
    end

    test "adapter_type inclusion validation" do
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_b",
        adapter_type: "bogus"
      )
      refute config.valid?
      assert_includes config.errors[:adapter_type], "is not included in the list"
    end

    test "secret_ref format validation rejects bare names and invalid schemes" do
      config = TenantConnectionConfig.new(
        tenant_identifier: TENANT_A,
        adapter_type: "mock",
        secret_ref: "not-a-scheme-ref"
      )
      refute config.valid?
      assert config.errors[:secret_ref].any?

      config.secret_ref = "CORVID_BARE_NAME"
      refute config.valid?
    end

    test "secret_ref accepts scheme-qualified references" do
      config = TenantConnectionConfig.new(
        tenant_identifier: TENANT_A,
        adapter_type: "mock",
        secret_ref: "vault:corvid/tnt_example_a/fhir"
      )
      assert config.valid?
    end

    test "database check constraint rejects adapter_type bogus via update_columns" do
      config = TenantConnectionConfig.create!(
        tenant_identifier: TENANT_A,
        adapter_type: "mock"
      )
      assert_db_rejects(config, adapter_type: "bogus")
    end

    private

    def assert_db_rejects(record, attrs)
      error = assert_raises(ActiveRecord::StatementInvalid) do
        record.class.transaction(requires_new: true) do
          record.update_columns(attrs)
        end
      end
      message = error.cause&.message || error.message
      assert(
        message.match?(/check constraint|violates/i),
        "expected CHECK violation, got: #{message}"
      )
    end
  end
end
