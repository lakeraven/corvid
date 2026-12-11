# frozen_string_literal: true

require "test_helper"

module Corvid
  class AdapterFactoryHardeningTest < ActiveSupport::TestCase
    FHIR_ENDPOINT = "https://fhir.example.test/r4"
    ENV_REF = "env:CORVID_TEST_390_FACTORY_HARDENING_TOKEN"
    LEAK = "fake-secret-value-zz-9999"
    LEAK_MESSAGE = "GET https://vault.example.test/v1?token=#{LEAK} failed"
    PASSWORD = "fake-pw-0001"
    USERINFO_ENDPOINT = "https://svc_user:#{PASSWORD}@fhir.example.test/r4"

    setup do
      @previous_reader = Corvid.configuration.secret_reader
      @registered = []
    end

    teardown do
      restore_rails
      @registered.each { |type| AdapterFactory.unregister(type) }
      Corvid.configuration.secret_reader = @previous_reader
    end

    test "reader IOError at build becomes SecretUnavailableError without the message" do
      error = assert_raises(SecretUnavailableError) do
        AdapterFactory.build(fhir_config, secret_reader: leaking_reader)
      end

      assert_secret_not_chained(error)
    end

    test "reader IOError from token_source becomes SecretUnavailableError without the message" do
      adapter = AdapterFactory.build(fhir_config, secret_reader: leaking_reader(fail_after: 1))
      source = adapter.instance_variable_get(:@token_source)

      error = assert_raises(SecretUnavailableError) { source.call }

      assert_secret_not_chained(error)
    end

    test "SecretUnavailableError from the reader is a fresh error at build" do
      raised = []
      error = assert_raises(SecretUnavailableError) do
        AdapterFactory.build(fhir_config, secret_reader: chaining_reader(raised))
      end

      assert_fresh_unavailable(error, raised)
    end

    test "SecretUnavailableError from the reader is a fresh error via token_source" do
      raised = []
      adapter = AdapterFactory.build(
        fhir_config,
        secret_reader: chaining_reader(raised, fail_after: 1)
      )
      source = adapter.instance_variable_get(:@token_source)

      error = assert_raises(SecretUnavailableError) { source.call }

      assert_fresh_unavailable(error, raised)
    end

    test "base SecretReader NotImplementedError becomes a fresh SecretUnavailableError" do
      error = assert_raises(SecretUnavailableError) do
        AdapterFactory.build(fhir_config, secret_reader: SecretReader.new)
      end

      assert_nil error.cause
      assert_equal "tenant tnt_example_a adapter fhir secret is unavailable", error.message
      refute_includes error.message, "not implemented"
      refute_includes error.full_message, "not implemented"
    end

    test "nil secret_reader is AdapterConfigurationError" do
      Corvid.configuration.secret_reader = nil

      error = assert_raises(AdapterConfigurationError) { AdapterFactory.build(fhir_config) }

      assert_nil error.cause
      refute_includes error.message, LEAK
    end

    test "secret_reader without read is AdapterConfigurationError" do
      error = assert_raises(AdapterConfigurationError) do
        AdapterFactory.build(fhir_config, secret_reader: Object.new)
      end

      assert_nil error.cause
    end

    test "fhir endpoint with userinfo is AdapterConfigurationError without the endpoint" do
      calls = 0
      reader = Object.new
      reader.define_singleton_method(:read) do |_ref|
        calls += 1
        "fake-secret-value-a-0001"
      end
      config = fhir_config(endpoint: USERINFO_ENDPOINT)

      error = assert_raises(AdapterConfigurationError) do
        AdapterFactory.build(config, secret_reader: reader)
      end

      assert_equal 0, calls
      assert_nil error.cause
      refute_includes error.message, PASSWORD
      refute_includes error.message, "svc_user"
      refute_includes error.message, USERINFO_ENDPOINT
    end

    test "fhir endpoint with query fragment or a non-https scheme is refused" do
      [
        "https://fhir.example.test/r4?token=#{PASSWORD}",
        "https://fhir.example.test/r4##{PASSWORD}",
        "http://fhir.example.test/r4",
        "fhir.example.test/r4"
      ].each do |endpoint|
        error = assert_raises(AdapterConfigurationError) do
          AdapterFactory.build(fhir_config(endpoint: endpoint))
        end
        assert_nil error.cause
        refute_includes error.message, endpoint
        refute_includes error.message, PASSWORD
      end
    end

    test "FhirAdapter errors become AdapterConfigurationError without the endpoint" do
      bare = "https://fhir.example.test"
      error = assert_raises(AdapterConfigurationError) do
        AdapterFactory.build(fhir_config(endpoint: bare), secret_reader: quiet_reader)
      end

      assert_nil error.cause
      refute_includes error.message, bare
    end

    test "builder errors become AdapterConfigurationError without the original message" do
      AdapterFactory.register("rpms_direct") { |_config, _reader| raise IOError, LEAK_MESSAGE }
      @registered << "rpms_direct"
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "rpms_direct",
        secret_ref: "vault:corvid/tnt_example_a/rpms"
      )

      error = assert_raises(AdapterConfigurationError) { AdapterFactory.build(config) }

      assert_secret_not_chained(error)
    end

    test "builder NotImplementedError becomes AdapterConfigurationError without the original message" do
      AdapterFactory.register("rpms_direct") do |_config, _reader|
        raise NotImplementedError, LEAK_MESSAGE
      end
      @registered << "rpms_direct"
      config = TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "rpms_direct",
        secret_ref: "vault:corvid/tnt_example_a/rpms"
      )

      error = assert_raises(AdapterConfigurationError) { AdapterFactory.build(config) }

      assert_secret_not_chained(error)
      assert_equal "tenant tnt_example_a adapter rpms_direct is not configured", error.message
    end

    test "FhirAdapter NotImplementedError becomes AdapterConfigurationError without the original message" do
      error = with_fhir_new_raising(NotImplementedError, LEAK_MESSAGE) do
        assert_raises(AdapterConfigurationError) do
          AdapterFactory.build(fhir_config, secret_reader: quiet_reader)
        end
      end

      assert_secret_not_chained(error)
      assert_equal "tenant tnt_example_a adapter fhir is not configured", error.message
    end

    test "token_source captures secret_ref as a frozen string" do
      refs = []
      config = fhir_config
      adapter = AdapterFactory.build(config, secret_reader: recording_reader(refs))
      config.secret_ref = "env:CORVID_TEST_390_OTHER_NAME"
      source = adapter.instance_variable_get(:@token_source)

      source.call

      assert_equal [ ENV_REF, ENV_REF ], refs
      assert refs.all? { |ref| ref.is_a?(String) && ref.frozen? && ref == ENV_REF }
      refute refs.any? { |ref| ref.equal?(config.secret_ref) }
    end

    test "mock is refused in staging" do
      staging = ActiveSupport::StringInquirer.new("staging")
      Rails.stub(:env, staging) do
        error = assert_raises(AdapterConfigurationError) { AdapterFactory.build(mock_config) }
        assert_nil error.cause
      end
    end

    test "mock is built in development" do
      development = ActiveSupport::StringInquirer.new("development")
      Rails.stub(:env, development) do
        assert_instance_of Adapters::MockAdapter, AdapterFactory.build(mock_config)
      end
    end

    test "mock is refused when Rails env does not answer development or test" do
      Rails.stub(:env, Object.new) do
        assert_raises(AdapterConfigurationError) { AdapterFactory.build(mock_config) }
      end
    end

    test "mock is refused when Rails is not defined" do
      hidden = Object.send(:remove_const, :Rails)
      @hidden_rails = hidden

      assert_raises(AdapterConfigurationError) { AdapterFactory.build(mock_config) }
    ensure
      Object.const_set(:Rails, hidden) if hidden && !defined?(Rails)
      @hidden_rails = nil
    end

    private

    def fhir_config(endpoint: FHIR_ENDPOINT)
      TenantConnectionConfig.new(
        tenant_identifier: "tnt_example_a",
        adapter_type: "fhir",
        endpoint: endpoint,
        secret_ref: ENV_REF
      )
    end

    def mock_config
      TenantConnectionConfig.new(tenant_identifier: "tnt_example_b", adapter_type: "mock")
    end

    # A host reader that turns a transport failure into SecretUnavailableError
    # still chains the original IOError, whose message carries the fake value.
    def chaining_reader(raised, fail_after: 0)
      calls = 0
      reader = Object.new
      reader.define_singleton_method(:read) do |_ref|
        calls += 1
        return "fake-secret-value-a-0001" if calls <= fail_after

        raise IOError, LEAK_MESSAGE
      rescue IOError
        unavailable = SecretUnavailableError.new("vault down")
        raised << unavailable
        raise unavailable
      end
      reader
    end

    def assert_fresh_unavailable(error, raised)
      original = raised.last
      assert_instance_of IOError, original.cause
      assert_includes original.cause.message, LEAK
      refute_same original, error
      assert_nil error.cause
      assert_equal "tenant tnt_example_a adapter fhir secret is unavailable", error.message
      refute_includes error.message, LEAK
      refute_includes error.full_message, LEAK
    end

    def with_fhir_new_raising(error_class, message)
      singleton = Adapters::FhirAdapter.singleton_class
      singleton.alias_method(:hardening_original_new, :new)
      singleton.define_method(:new) do |*, **|
        raise error_class, message
      end
      yield
    ensure
      if singleton.method_defined?(:hardening_original_new)
        singleton.alias_method(:new, :hardening_original_new)
        singleton.remove_method(:hardening_original_new)
      end
    end

    def leaking_reader(fail_after: 0)
      calls = 0
      reader = Object.new
      reader.define_singleton_method(:read) do |_ref|
        calls += 1
        raise IOError, LEAK_MESSAGE if calls > fail_after

        "fake-secret-value-a-0001"
      end
      reader
    end

    def quiet_reader
      reader = Object.new
      reader.define_singleton_method(:read) { |_ref| "fake-secret-value-a-0001" }
      reader
    end

    def recording_reader(refs)
      reader = Object.new
      reader.define_singleton_method(:read) do |ref|
        refs << ref
        "fake-secret-value-a-0001"
      end
      reader
    end

    def assert_secret_not_chained(error)
      assert_nil error.cause
      refute_includes error.message, LEAK
      refute_includes error.full_message, LEAK
      cause = error.cause
      while cause
        refute_includes cause.message.to_s, LEAK
        cause = cause.cause
      end
    end

    def restore_rails
      return if defined?(Rails) || @hidden_rails.nil?

      Object.const_set(:Rails, @hidden_rails)
    end
  end
end
