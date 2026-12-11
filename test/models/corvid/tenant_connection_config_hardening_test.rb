# frozen_string_literal: true

require "test_helper"

module Corvid
  class TenantConnectionConfigHardeningTest < ActiveSupport::TestCase
    TENANT_A = "tnt_example_a"
    PASSWORD = "fake-pw-0001"
    USERINFO_ENDPOINT = "https://svc_user:#{PASSWORD}@fhir.example.test/r4"
    VALID_ENDPOINT = "https://fhir.example.test/r4"
    VALID_REF = "env:CORVID_TNT_EXAMPLE_A_FHIR_TOKEN"

    setup do
      TenantConnectionConfig.delete_all
    end

    teardown do
      TenantConnectionConfig.delete_all
      restore_env_reference
    end

    test "endpoint with userinfo is invalid and the error does not include it" do
      config = new_config(endpoint: USERINFO_ENDPOINT, secret_ref: VALID_REF, adapter_type: "fhir")

      refute config.save
      refute_echo(config, PASSWORD)
      refute_echo(config, "svc_user")
      refute_echo(config, USERINFO_ENDPOINT)
      assert_empty TenantConnectionConfig.all
    end

    test "endpoint rejects query fragment and non-https urls" do
      [
        "https://fhir.example.test/r4?token=#{PASSWORD}",
        "https://fhir.example.test/r4##{PASSWORD}",
        "http://fhir.example.test/r4",
        "https:///r4",
        "fhir.example.test/r4"
      ].each do |endpoint|
        config = new_config(endpoint: endpoint, secret_ref: VALID_REF, adapter_type: "fhir")
        refute config.valid?, endpoint
        refute_echo(config, PASSWORD)
        refute_echo(config, endpoint)
      end
    end

    test "a path-qualified https endpoint is valid" do
      config = new_config(
        endpoint: "https://fhir.example.test:8443/r4",
        secret_ref: VALID_REF,
        adapter_type: "fhir"
      )

      assert config.save
    end

    test "env secret_ref must match the Env reader grammar" do
      secret = "fake-secret-value-zz-9999"
      config = new_config(secret_ref: "env:#{secret}")

      refute config.valid?
      refute_echo(config, secret)

      leading = new_config(tenant_identifier: "tnt_example_b", secret_ref: "env:_LEADING")
      refute leading.valid?
      refute_echo(leading, "_LEADING")
    end

    test "env secret_ref validation uses SecretReader::Env::ENV_REFERENCE" do
      with_env_reference(/\Aenv:(SHARED_GRAMMAR_PROBE)\z/) do
        accepted = new_config(secret_ref: "env:SHARED_GRAMMAR_PROBE")
        rejected = new_config(
          tenant_identifier: "tnt_example_b",
          secret_ref: "env:CORVID_TNT_EXAMPLE_A_FHIR_TOKEN"
        )

        assert accepted.valid?
        refute rejected.valid?
      end
    end

    test "tenant_identifier rejects leading or trailing whitespace" do
      [ " tnt_example_a", "tnt_example_a ", " tnt_example_a ", "\ttnt_example_a", "tnt_example_a\n" ].each do |identifier|
        config = new_config(tenant_identifier: identifier)
        refute config.valid?, identifier.inspect
        assert_includes config.errors[:tenant_identifier], "can't have leading or trailing whitespace"
      end

      assert new_config.valid?
    end

    test "database rejects a whitespace-only tenant_identifier" do
      config = TenantConnectionConfig.create!(tenant_identifier: TENANT_A, adapter_type: "mock")

      error = assert_raises(ActiveRecord::StatementInvalid) do
        config.class.transaction(requires_new: true) do
          config.update_columns(tenant_identifier: "  ")
        end
      end

      message = error.cause&.message || error.message
      assert_match(/check constraint|violates/i, message)
    end

    private

    def new_config(tenant_identifier: TENANT_A, adapter_type: "mock", endpoint: nil, secret_ref: nil)
      TenantConnectionConfig.new(
        tenant_identifier: tenant_identifier,
        adapter_type: adapter_type,
        endpoint: endpoint,
        secret_ref: secret_ref
      )
    end

    def refute_echo(config, secret)
      blob = [
        config.errors.full_messages.join("\n"),
        config.errors.map(&:message).join("\n"),
        config.errors.details.inspect,
        config.errors.inspect
      ].join("\n")
      refute_includes blob, secret
    end

    def with_env_reference(pattern)
      klass = SecretReader::Env
      @original_env_reference = klass::ENV_REFERENCE
      klass.send(:remove_const, :ENV_REFERENCE)
      klass.const_set(:ENV_REFERENCE, pattern)
      yield
    ensure
      restore_env_reference
    end

    def restore_env_reference
      return if @original_env_reference.nil?

      klass = SecretReader::Env
      klass.send(:remove_const, :ENV_REFERENCE) if klass.const_defined?(:ENV_REFERENCE, false)
      klass.const_set(:ENV_REFERENCE, @original_env_reference)
      @original_env_reference = nil
    end
  end
end
