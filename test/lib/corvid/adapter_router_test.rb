# frozen_string_literal: true

require "test_helper"

module Corvid
  class AdapterRouterTest < ActiveSupport::TestCase
    include ActiveSupport::Testing::TimeHelpers

    TENANT_A = "tnt_example_a"
    TENANT_B = "tnt_example_b"
    FHIR_ENDPOINT_A = "https://fhir.example.test/r4"
    ENV_VAR_A = "CORVID_TEST_390_ROUTER_TNT_A_TOKEN"
    ENV_REF_A = "env:#{ENV_VAR_A}"
    FAKE_SECRET = "fake-secret-value-a-0001"

    setup do
      @previous_env_a = ENV[ENV_VAR_A]
      ENV.delete(ENV_VAR_A)
      TenantConnectionConfig.delete_all
      AdapterRouter.reset!
      config = Corvid.configuration
      @previous_ttl = config.adapter_router_ttl
      @previous_reader = config.secret_reader
      @previous_adapter = config.adapter
    end

    teardown do
      TenantConnectionConfig.delete_all
      AdapterRouter.reset!
      TenantContext.reset!
      config = Corvid.configuration
      config.adapter_router_ttl = @previous_ttl
      config.secret_reader = @previous_reader
      config.adapter = @previous_adapter
      if @previous_env_a.nil?
        ENV.delete(ENV_VAR_A)
      else
        ENV[ENV_VAR_A] = @previous_env_a
      end
    end

    test "two tenants resolve to distinct adapter types and fhir base_url" do
      ENV[ENV_VAR_A] = FAKE_SECRET
      TenantConnectionConfig.create!(
        tenant_identifier: TENANT_A,
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT_A,
        secret_ref: ENV_REF_A
      )
      TenantConnectionConfig.create!(
        tenant_identifier: TENANT_B,
        adapter_type: "mock"
      )

      adapter_a = AdapterRouter.resolve(TENANT_A)
      adapter_b = AdapterRouter.resolve(TENANT_B)

      assert_instance_of Adapters::FhirAdapter, adapter_a
      assert_instance_of Adapters::MockAdapter, adapter_b
      assert_equal FHIR_ENDPOINT_A, adapter_a.base_url
      refute_same adapter_a, adapter_b
    end

    test "resolve raises UnknownTenantError for unknown blank and nil tenant" do
      assert_raises(UnknownTenantError) { AdapterRouter.resolve(nil) }
      assert_raises(UnknownTenantError) { AdapterRouter.resolve("") }
      assert_raises(UnknownTenantError) { AdapterRouter.resolve("   ") }
      assert_raises(UnknownTenantError) { AdapterRouter.resolve("tnt_nonexistent") }
    end

    test "resolve never returns global Corvid.adapter" do
      global = Adapters::MockAdapter.new
      Corvid.configure { |c| c.adapter = global }

      assert_raises(UnknownTenantError) { AdapterRouter.resolve(TENANT_A) }

      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")

      resolved = AdapterRouter.resolve(TENANT_B)
      refute_same global, resolved
    end

    test "resolve raises CrossTenantAccessError when ambient tenant differs" do
      TenantConnectionConfig.create!(tenant_identifier: TENANT_A, adapter_type: "mock")
      TenantContext.current_tenant_identifier = TENANT_B
      assert_raises(CrossTenantAccessError) { AdapterRouter.resolve(TENANT_A) }
    end

    test "resolve succeeds when ambient tenant matches requested tenant" do
      TenantConnectionConfig.create!(tenant_identifier: TENANT_A, adapter_type: "mock")
      TenantContext.current_tenant_identifier = TENANT_A
      assert_instance_of Adapters::MockAdapter, AdapterRouter.resolve(TENANT_A)
    end

    test "cache returns same object for repeated resolve within TTL" do
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      first = AdapterRouter.resolve(TENANT_B)
      second = AdapterRouter.resolve(TENANT_B)
      assert_same first, second
    end

    test "config update invalidates cache and returns new adapter" do
      config = TenantConnectionConfig.create!(
        tenant_identifier: TENANT_B,
        adapter_type: "mock"
      )
      first = AdapterRouter.resolve(TENANT_B)
      config.update!(endpoint: "https://fhir.example.test/r4-alt")
      second = AdapterRouter.resolve(TENANT_B)
      refute_same first, second
    end

    test "updating tenant A's config does not evict tenant B's cached adapter" do
      config_a = TenantConnectionConfig.create!(tenant_identifier: TENANT_A, adapter_type: "mock")
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      AdapterRouter.resolve(TENANT_A)
      cached_b = AdapterRouter.resolve(TENANT_B)

      config_a.update!(endpoint: "https://fhir.example.test/r4-alt")
      assert_same cached_b, AdapterRouter.resolve(TENANT_B)
    end

    test "destroyed config raises UnknownTenantError on next resolve" do
      config = TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      AdapterRouter.resolve(TENANT_B)
      config.destroy!
      assert_raises(UnknownTenantError) { AdapterRouter.resolve(TENANT_B) }
    end

    test "TTL expiry yields new adapter object" do
      Corvid.configuration.adapter_router_ttl = 60
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      first = AdapterRouter.resolve(TENANT_B)
      travel 61.seconds do
        second = AdapterRouter.resolve(TENANT_B)
        refute_same first, second
      end
    end

    test "invalidate drops one tenant cache entry only" do
      TenantConnectionConfig.create!(tenant_identifier: TENANT_A, adapter_type: "mock")
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      cached_a = AdapterRouter.resolve(TENANT_A)
      cached_b = AdapterRouter.resolve(TENANT_B)

      AdapterRouter.invalidate(TENANT_A)
      assert_same cached_b, AdapterRouter.resolve(TENANT_B)
      refute_same cached_a, AdapterRouter.resolve(TENANT_A)
    end

    test "reset! drops all cache entries" do
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      first = AdapterRouter.resolve(TENANT_B)
      AdapterRouter.reset!
      second = AdapterRouter.resolve(TENANT_B)
      refute_same first, second
    end

    test "an unresolvable secret raises SecretUnavailableError and caches nothing" do
      TenantConnectionConfig.create!(
        tenant_identifier: TENANT_A,
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT_A,
        secret_ref: ENV_REF_A
      )
      assert_raises(SecretUnavailableError) { AdapterRouter.resolve(TENANT_A) }

      ENV[ENV_VAR_A] = FAKE_SECRET
      adapter = AdapterRouter.resolve(TENANT_A)
      assert_instance_of Adapters::FhirAdapter, adapter
      assert_same adapter, AdapterRouter.resolve(TENANT_A)
    end

    test "secret value absent from config attributes inspect adapter inspect and errors" do
      ENV[ENV_VAR_A] = FAKE_SECRET
      config = TenantConnectionConfig.create!(
        tenant_identifier: TENANT_A,
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT_A,
        secret_ref: ENV_REF_A
      )
      adapter = AdapterRouter.resolve(TENANT_A)

      [ config.attributes.to_s, config.inspect, adapter.inspect ].each do |text|
        refute_includes text, FAKE_SECRET
      end

      ENV.delete(ENV_VAR_A)
      AdapterRouter.reset!
      TenantConnectionConfig.update_all(secret_ref: ENV_REF_A)
      error = assert_raises(SecretUnavailableError) { AdapterRouter.resolve(TENANT_A) }
      refute_includes error.message, FAKE_SECRET
    end

    test "AdapterRouter inspect does not embed secret values" do
      ENV[ENV_VAR_A] = FAKE_SECRET
      TenantConnectionConfig.create!(
        tenant_identifier: TENANT_A,
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT_A,
        secret_ref: ENV_REF_A
      )
      AdapterRouter.resolve(TENANT_A)
      refute_includes AdapterRouter.inspect, FAKE_SECRET
    end

    test "concurrent resolves never cross tenant adapters" do
      ENV[ENV_VAR_A] = FAKE_SECRET
      TenantConnectionConfig.create!(
        tenant_identifier: TENANT_A,
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT_A,
        secret_ref: ENV_REF_A
      )
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")

      results = {}
      errors = []
      mutex = Mutex.new
      threads = [ TENANT_A, TENANT_B ].map do |tenant|
        Thread.new do
          first_in_thread = nil
          50.times do
            adapter = AdapterRouter.resolve(tenant)
            first_in_thread ||= adapter
            unless adapter.equal?(first_in_thread)
              mutex.synchronize { errors << "inconsistent cache for #{tenant}" }
            end
            mutex.synchronize { results[tenant] ||= adapter }
            unless adapter.is_a?(tenant == TENANT_A ? Adapters::FhirAdapter : Adapters::MockAdapter)
              mutex.synchronize { errors << "wrong class for #{tenant}" }
            end
          end
        rescue StandardError => e
          mutex.synchronize { errors << e.message }
        end
      end
      threads.each(&:join)
      assert_empty errors
      assert_instance_of Adapters::FhirAdapter, results[TENANT_A]
      assert_instance_of Adapters::MockAdapter, results[TENANT_B]
      refute_same results[TENANT_A], results[TENANT_B]
    end

    test "configuration defaults secret_reader Env and adapter_router_ttl 60" do
      config = Configuration.new
      assert_instance_of SecretReader::Env, config.secret_reader
      assert_equal 60, config.adapter_router_ttl
    end
  end
end
