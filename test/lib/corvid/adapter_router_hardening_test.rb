# frozen_string_literal: true

require "test_helper"
require "timeout"

module Corvid
  class AdapterRouterHardeningTest < ActiveSupport::TestCase
    include ActiveSupport::Testing::TimeHelpers

    TENANT_A = "tnt_example_a"
    TENANT_B = "tnt_example_b"
    FHIR_ENDPOINT = "https://fhir.example.test/r4"
    ENV_VAR = "CORVID_TEST_390_ROUTER_HARDENING_TOKEN"
    ENV_REF = "env:#{ENV_VAR}"
    FAKE_SECRET = "fake-secret-value-a-0001"
    ALT_REF = "env:CORVID_TEST_390_ROUTER_HARDENING_ALT"

    setup do
      @previous_env = ENV[ENV_VAR]
      ENV.delete(ENV_VAR)
      TenantConnectionConfig.delete_all
      AdapterRouter.reset!
      configuration = Corvid.configuration
      @previous_ttl = configuration.adapter_router_ttl
      @previous_reader = configuration.secret_reader
    end

    teardown do
      AdapterFactory.unregister("rpms_direct")
      AdapterFactory.unregister("rpms_connector")
      TenantConnectionConfig.delete_all
      AdapterRouter.reset!
      TenantContext.reset!
      configuration = Corvid.configuration
      configuration.adapter_router_ttl = @previous_ttl
      configuration.secret_reader = @previous_reader
      restore_env
    end

    test "a slow secret read does not delay another tenant's cached resolve" do
      entered = Queue.new
      Corvid.configuration.secret_reader = slow_reader(entered)
      create_fhir(TENANT_A)
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      AdapterRouter.resolve(TENANT_B)

      error = nil
      resolver = Thread.new do
        AdapterRouter.resolve(TENANT_A)
      rescue StandardError => e
        error = e
        entered << :failed
      end

      Timeout.timeout(3) { assert_equal :reading, entered.pop }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      cached = AdapterRouter.resolve(TENANT_B)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert_nil error
      assert_instance_of Adapters::MockAdapter, cached
      assert_operator elapsed, :<, 0.2
    ensure
      resolver&.join
    end

    test "a builder may inspect the router and resolve another tenant" do
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      seen = nil
      own = nil
      AdapterFactory.register("rpms_direct") do |_config, _reader|
        AdapterRouter.inspect
        seen = AdapterRouter.resolve(TENANT_B)
        own = Adapters::MockAdapter.new
      end
      TenantConnectionConfig.create!(
        tenant_identifier: TENANT_A,
        adapter_type: "rpms_direct",
        secret_ref: "vault:corvid/tnt_example_a/rpms"
      )

      resolved = AdapterRouter.resolve(TENANT_A)

      assert_same own, resolved
      assert_instance_of Adapters::MockAdapter, seen
      refute_same seen, resolved
    end

    test "config update during a resolve loop completes" do
      config = TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      stop = false
      errors = []
      ready = Queue.new
      resolver = Thread.new do
        ready << AdapterRouter.resolve(TENANT_B)
        AdapterRouter.resolve(TENANT_B) until stop
      rescue StandardError => e
        errors << e
      end

      joined = nil
      begin
        Timeout.timeout(5) do
          ready.pop
          config.update!(endpoint: "https://fhir.example.test/r4-alt")
        end
      ensure
        stop = true
        joined = resolver&.join(5)
      end

      assert_same resolver, joined
      assert_empty errors
      assert_equal "https://fhir.example.test/r4-alt", config.reload.endpoint
    end

    test "update while resolve is in the config lookup completes" do
      config = TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      AdapterRouter.resolve(TENANT_B)
      entered = Queue.new
      release = Queue.new
      install_blocking_find_by(entered, release)
      resolver = Thread.new do
        Thread.current[:block_tenant_lookup] = true
        AdapterRouter.resolve(TENANT_B)
      end

      joined = nil
      begin
        Timeout.timeout(3) do
          entered.pop
          config.update!(endpoint: "https://fhir.example.test/r4-lookup")
        end
        release << true
        joined = resolver.join(3)
      ensure
        release << true if release && joined.nil?
        resolver&.join(3) if joined.nil?
        remove_blocking_find_by
      end

      assert_same resolver, joined
      assert_instance_of Adapters::MockAdapter, resolver.value
      assert_equal "https://fhir.example.test/r4-lookup", config.reload.endpoint
    end

    test "update_all endpoint is used on the next resolve" do
      ENV[ENV_VAR] = FAKE_SECRET
      create_fhir(TENANT_A)
      first = AdapterRouter.resolve(TENANT_A)
      moved = "https://fhir.example.test/r4-moved"
      TenantConnectionConfig.where(tenant_identifier: TENANT_A).update_all(endpoint: moved)

      second = AdapterRouter.resolve(TENANT_A)

      assert_equal moved, second.base_url
      refute_same first, second
    end

    test "update_all secret_ref is read on the next resolve" do
      refs = []
      Corvid.configuration.secret_reader = recording_reader(refs)
      create_fhir(TENANT_A)
      AdapterRouter.resolve(TENANT_A)
      refs.clear
      TenantConnectionConfig.where(tenant_identifier: TENANT_A).update_all(secret_ref: ALT_REF)

      AdapterRouter.resolve(TENANT_A)

      assert_equal [ ALT_REF ], refs
    end

    test "update_all adapter_type is used on the next resolve" do
      Corvid.configuration.secret_reader = recording_reader([])
      create_fhir(TENANT_A)
      first = AdapterRouter.resolve(TENANT_A)
      TenantConnectionConfig.where(tenant_identifier: TENANT_A).update_all(adapter_type: "mock")

      second = AdapterRouter.resolve(TENANT_A)

      assert_instance_of Adapters::FhirAdapter, first
      assert_instance_of Adapters::MockAdapter, second
    end

    test "replacing secret_reader rebuilds and the new adapter reads with it" do
      reads = []
      Corvid.configuration.secret_reader = tagged_reader(reads, :first, FAKE_SECRET)
      create_fhir(TENANT_A)
      first = AdapterRouter.resolve(TENANT_A)
      Corvid.configuration.secret_reader = tagged_reader(reads, :second, "fake-secret-value-b-0002")

      second = AdapterRouter.resolve(TENANT_A)
      source = second.instance_variable_get(:@token_source)

      refute_same first, second
      assert_equal "fake-secret-value-b-0002", source.call
      assert_includes reads, [ :second, ENV_REF ]
    end

    test "renaming tenant_identifier drops the old cache key" do
      config = TenantConnectionConfig.create!(tenant_identifier: TENANT_A, adapter_type: "mock")
      AdapterRouter.resolve(TENANT_A)

      config.update!(tenant_identifier: TENANT_B)

      assert_raises(UnknownTenantError) { AdapterRouter.resolve(TENANT_A) }
      assert_instance_of Adapters::MockAdapter, AdapterRouter.resolve(TENANT_B)
    end

    test "invalid adapter_router_ttl raises on the first resolve" do
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      leaked = "fake-secret-value-zz-9999"
      [ leaked, -1, -0.5, nil, Float::NAN, Float::INFINITY, -1.second, Object.new ].each do |bad|
        Corvid.configuration.adapter_router_ttl = bad
        error = assert_raises(AdapterConfigurationError) { AdapterRouter.resolve(TENANT_B) }
        assert_nil error.cause
        refute_includes error.message, leaked
      end
    end

    test "float duration and zero ttls are accepted" do
      TenantConnectionConfig.create!(tenant_identifier: TENANT_B, adapter_type: "mock")
      Corvid.configuration.adapter_router_ttl = 60.0
      first = AdapterRouter.resolve(TENANT_B)
      assert_same first, AdapterRouter.resolve(TENANT_B)

      Corvid.configuration.adapter_router_ttl = 0
      refute_same AdapterRouter.resolve(TENANT_B), AdapterRouter.resolve(TENANT_B)

      Corvid.configuration.adapter_router_ttl = 2.seconds
      AdapterRouter.reset!
      cached = AdapterRouter.resolve(TENANT_B)
      assert_same cached, AdapterRouter.resolve(TENANT_B)
      travel 3.seconds do
        refute_same cached, AdapterRouter.resolve(TENANT_B)
      end
    end

    test "a tenant identifier with a control character is unknown and not echoed" do
      [ "a\u0000b", "a\nb", "a\tb", "a\u007Fb" ].each do |id|
        error = assert_raises(UnknownTenantError) { AdapterRouter.resolve(id) }

        assert_equal "unknown tenant", error.message
        refute_includes error.message, id
        refute_includes error.full_message, id
      end
    end

    test "an invalid UTF-8 tenant identifier is unknown and not echoed" do
      [
        "\xFF".b.force_encoding(Encoding::UTF_8),
        "\xc3\x28".b.force_encoding(Encoding::UTF_8),
        (+"a\xFFb").force_encoding(Encoding::UTF_8)
      ].each do |id|
        refute id.valid_encoding?

        error = assert_raises(UnknownTenantError) { AdapterRouter.resolve(id) }

        assert_equal "unknown tenant", error.message
        assert_predicate error.message, :valid_encoding?
      end
    end

    test "a tenant identifier longer than 255 characters is unknown and not echoed" do
      id = "t" * 256

      error = assert_raises(UnknownTenantError) { AdapterRouter.resolve(id) }

      assert_equal "unknown tenant", error.message
      refute_includes error.message, id
      refute_includes error.full_message, id
    end

    test "an unknown tenant identifier that passed the check is echoed" do
      id = "t" * 255

      error = assert_raises(UnknownTenantError) { AdapterRouter.resolve(id) }

      assert_equal "unknown tenant #{id}", error.message

      named = assert_raises(UnknownTenantError) { AdapterRouter.resolve("tnt_checked") }
      assert_equal "unknown tenant tnt_checked", named.message
    end

    test "whitespace ambient tenant cannot resolve another tenant" do
      TenantConnectionConfig.create!(tenant_identifier: TENANT_A, adapter_type: "mock")
      [ "   ", "", "\t", " #{TENANT_A}" ].each do |ambient|
        TenantContext.current_tenant_identifier = ambient
        assert_raises(CrossTenantAccessError) { AdapterRouter.resolve(TENANT_A) }
      end
    end

    private

    def restore_env
      if @previous_env.nil?
        ENV.delete(ENV_VAR)
      else
        ENV[ENV_VAR] = @previous_env
      end
    end

    def create_fhir(tenant_identifier)
      TenantConnectionConfig.create!(
        tenant_identifier: tenant_identifier,
        adapter_type: "fhir",
        endpoint: FHIR_ENDPOINT,
        secret_ref: ENV_REF
      )
    end

    def slow_reader(entered)
      reader = Object.new
      reader.define_singleton_method(:read) do |_ref|
        entered << :reading
        sleep 0.5
        FAKE_SECRET
      end
      reader
    end

    def recording_reader(refs, value = FAKE_SECRET)
      reader = Object.new
      reader.define_singleton_method(:read) do |ref|
        refs << ref
        value
      end
      reader
    end

    def tagged_reader(reads, tag, value)
      reader = Object.new
      reader.define_singleton_method(:read) do |ref|
        reads << [ tag, ref ]
        value
      end
      reader
    end

    def install_blocking_find_by(entered, release)
      original = TenantConnectionConfig.method(:find_by)
      @find_by_stubbed = true
      TenantConnectionConfig.define_singleton_method(:find_by) do |*args, &block|
        if Thread.current[:block_tenant_lookup]
          Thread.current[:block_tenant_lookup] = false
          entered << true
          release.pop
        end
        original.call(*args, &block)
      end
    end

    def remove_blocking_find_by
      return unless @find_by_stubbed

      singleton = TenantConnectionConfig.singleton_class
      singleton.send(:remove_method, :find_by) if singleton.instance_methods(false).include?(:find_by)
      @find_by_stubbed = false
    end
  end
end
