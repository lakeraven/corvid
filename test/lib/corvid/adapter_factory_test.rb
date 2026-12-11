# frozen_string_literal: true

require "test_helper"

module Corvid
  class AdapterFactoryTest < ActiveSupport::TestCase
    FHIR_ENDPOINT = "https://fhir.example.test/r4"
    ENV_VAR = "CORVID_TEST_390_FACTORY_TOKEN"
    ENV_REF = "env:#{ENV_VAR}"
    FAKE_SECRET = "fake-secret-value-a-0001"

    setup do
      @previous_env = ENV[ENV_VAR]
      ENV.delete(ENV_VAR)
      @registered_types = []
    end

    teardown do
      @registered_types.each { |type| AdapterFactory.unregister(type) }
      if @previous_env.nil?
        ENV.delete(ENV_VAR)
      else
        ENV[ENV_VAR] = @previous_env
      end
    end

    test "build mock returns MockAdapter" do
      config = TenantConnectionConfig.new(tenant_identifier: "tnt_example_b", adapter_type: "mock")
      adapter = AdapterFactory.build(config)
      assert_instance_of Adapters::MockAdapter, adapter
    end

    test "build fhir returns FhirAdapter with configured base_url" do
      ENV[ENV_VAR] = FAKE_SECRET
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT,
        secret_ref: ENV_REF
      )
      adapter = AdapterFactory.build(config)
      assert_instance_of Adapters::FhirAdapter, adapter
      assert_equal FHIR_ENDPOINT, adapter.base_url
    end

    test "build fhir without endpoint raises AdapterConfigurationError" do
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "fhir",
        secret_ref: ENV_REF
      )
      assert_raises(AdapterConfigurationError) { AdapterFactory.build(config) }
    end

    test "build fhir without secret_ref raises AdapterConfigurationError" do
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT
      )
      assert_raises(AdapterConfigurationError) { AdapterFactory.build(config) }
    end

    test "build fhir eager-read raises SecretUnavailableError when secret is missing" do
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT,
        secret_ref: ENV_REF
      )
      error = assert_raises(SecretUnavailableError) { AdapterFactory.build(config) }
      refute_includes error.message, FAKE_SECRET
    end

    test "build rpms_direct raises UnsupportedAdapterTypeError" do
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "rpms_direct",
        secret_ref: "vault:corvid/tnt_example_a/rpms"
      )
      assert_raises(UnsupportedAdapterTypeError) { AdapterFactory.build(config) }
    end

    test "build rpms_connector raises UnsupportedAdapterTypeError" do
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "rpms_connector",
        connector_identifier: "conn_example_001"
      )
      assert_raises(UnsupportedAdapterTypeError) { AdapterFactory.build(config) }
    end

    test "build bogus adapter_type on unsaved config raises UnsupportedAdapterTypeError" do
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "bogus"
      )
      assert_raises(UnsupportedAdapterTypeError) { AdapterFactory.build(config) }
    end

    test "register accepts rpms_direct and build uses registered builder" do
      built = Adapters::MockAdapter.new
      AdapterFactory.register("rpms_direct") { |_config, _reader| built }
      @registered_types << "rpms_direct"

      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "rpms_direct",
        secret_ref: "vault:corvid/tnt_example_a/rpms"
      )
      assert_same built, AdapterFactory.build(config)
    end

    test "register rejects fhir mock and unknown types with ArgumentError" do
      assert_raises(ArgumentError) { AdapterFactory.register("fhir") { |_| } }
      assert_raises(ArgumentError) { AdapterFactory.register("mock") { |_| } }
      assert_raises(ArgumentError) { AdapterFactory.register("bogus") { |_| } }
    end

    test "unregister removes a registration" do
      AdapterFactory.register("rpms_connector") { |_| Adapters::MockAdapter.new }
      @registered_types << "rpms_connector"
      AdapterFactory.unregister("rpms_connector")
      @registered_types.delete("rpms_connector")

      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "rpms_connector",
        connector_identifier: "conn_example_001"
      )
      assert_raises(UnsupportedAdapterTypeError) { AdapterFactory.build(config) }
    end

    test "builder returning non-Base raises AdapterConfigurationError" do
      AdapterFactory.register("rpms_direct") { |_config, _reader| Object.new }
      @registered_types << "rpms_direct"

      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "rpms_direct",
        secret_ref: "vault:corvid/tnt_example_a/rpms"
      )
      assert_raises(AdapterConfigurationError) { AdapterFactory.build(config) }
    end

    test "mock refused in production" do
      config = TenantConnectionConfig.new(tenant_identifier: "tnt_example_b", adapter_type: "mock")
      production = ActiveSupport::StringInquirer.new("production")
      Rails.stub(:env, production) do
        assert_raises(AdapterConfigurationError) { AdapterFactory.build(config) }
      end
    end

    test "fhir token_source re-reads secret on each call" do
      secret_values = %w[
        fake-secret-value-a-0001
        fake-secret-value-b-0002
        fake-secret-value-c-0003
      ]
      refs_read = []
      remaining = secret_values.dup
      reader = Object.new
      reader.define_singleton_method(:read) do |ref|
        refs_read << ref
        remaining.shift
      end

      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT,
        secret_ref: ENV_REF
      )
      adapter = AdapterFactory.build(config, secret_reader: reader)
      assert_equal 1, refs_read.length
      assert refs_read.all? { |ref| ref == ENV_REF }

      token_source = adapter.instance_variable_get(:@token_source)
      assert_equal "fake-secret-value-b-0002", token_source.call
      assert_equal "fake-secret-value-c-0003", token_source.call
      assert_equal 3, refs_read.length
      assert refs_read.all? { |ref| ref == ENV_REF }
    end

    test "resolution error hierarchy" do
      assert_operator UnknownTenantError, :<, AdapterResolutionError
      assert_operator UnsupportedAdapterTypeError, :<, AdapterResolutionError
      assert_operator AdapterConfigurationError, :<, AdapterResolutionError
      assert_operator SecretUnavailableError, :<, AdapterResolutionError
    end

    test "build uses Corvid.configuration.secret_reader by default" do
      default_reader = Corvid.configuration.secret_reader
      assert_instance_of SecretReader::Env, default_reader

      ENV[ENV_VAR] = FAKE_SECRET
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT,
        secret_ref: ENV_REF
      )
      assert_instance_of Adapters::FhirAdapter, AdapterFactory.build(config)
    end
  end
end
