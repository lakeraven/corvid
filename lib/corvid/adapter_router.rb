# frozen_string_literal: true

module Corvid
  # Resolves one tenant's adapter from TenantConnectionConfig.
  # Every resolve reloads that row. The cache mutex covers only hash
  # reads and writes. The config load, the secret read, and the builder
  # run outside it, so a save's after_commit invalidate cannot deadlock
  # a resolve, and a builder may call resolve or inspect. Two threads
  # may build the same tenant at once. The last write wins, and each
  # caller gets the adapter built from the row it loaded.
  #
  # A hit requires the same fingerprint, the same secret_reader object
  # (equal?), and a built_at inside adapter_router_ttl. The fingerprint
  # is id, tenant_identifier, adapter_type, endpoint, secret_ref,
  # connector_identifier, and updated_at. An edit through update_all or
  # update_columns is noticed on the next resolve, because those writes
  # skip updated_at and after_commit. Replacing
  # Corvid.configuration.secret_reader misses too. A failed build is not
  # stored. This process also drops an entry when the config row commits.
  # Other processes see the new row on their next resolve, or when the
  # TTL expires. Resolve never consults Corvid.adapter.
  #
  # adapter_router_ttl must be a non-negative Integer, Float, or
  # ActiveSupport::Duration. Anything else raises AdapterConfigurationError
  # on the first resolve. A non-nil ambient tenant that is not the
  # requested tenant, including a whitespace-only ambient tenant, raises
  # CrossTenantAccessError.
  #
  # A tenant identifier must be a valid-encoding String of 1 to 255
  # characters after the blank check, with no control characters.
  # Anything else raises UnknownTenantError "unknown tenant" and does
  # not echo the value. An id is echoed only after it passed that check.
  module AdapterRouter
    FINGERPRINT_ATTRIBUTES = %i[
      id tenant_identifier adapter_type endpoint secret_ref connector_identifier updated_at
    ].freeze

    @mutex = Mutex.new
    @cache = {}

    class << self
      def resolve(tenant_identifier)
        id = require_tenant_identifier!(tenant_identifier)
        refuse_cross_tenant!(id)
        ttl = require_ttl!
        config = fetch_config(id)
        reader = Corvid.configuration.secret_reader
        signature = fingerprint(config)
        cached = @mutex.synchronize { cached_adapter(id, signature, reader, ttl) }
        return cached if cached

        built = AdapterFactory.build(config, secret_reader: reader)
        @mutex.synchronize { remember(id, signature, reader, built) }
        built
      end

      def invalidate(tenant_identifier)
        @mutex.synchronize { @cache.delete(tenant_identifier) }
      end

      def reset!
        @mutex.synchronize { @cache.clear }
      end

      # Cached tenant identifiers only. Adapter objects and secrets stay out.
      def inspect
        tenants = @mutex.synchronize { @cache.keys }
        "#<#{name} tenants=#{tenants.inspect}>"
      end

      private

      def require_tenant_identifier!(tenant_identifier)
        return tenant_identifier if acceptable_tenant_identifier?(tenant_identifier)

        raise UnknownTenantError, "unknown tenant"
      end

      # valid_encoding? is first: strip and the control check raise on
      # invalid UTF-8. Length is checked only after the blank check.
      def acceptable_tenant_identifier?(value)
        return false unless value.is_a?(String)
        return false unless value.valid_encoding?
        return false if value.strip.empty?
        return false unless value.length.between?(1, 255)
        return false if value.match?(/[[:cntrl:]]/)

        true
      end

      def refuse_cross_tenant!(tenant_identifier)
        ambient = TenantContext.current_tenant_identifier
        return if ambient.nil? || ambient == tenant_identifier

        raise CrossTenantAccessError,
          "tenant #{ambient} cannot resolve tenant #{tenant_identifier}"
      end

      def require_ttl!
        seconds = ttl_seconds(Corvid.configuration.adapter_router_ttl)
        return seconds unless seconds.nil?

        raise AdapterConfigurationError, "adapter_router_ttl is not configured", cause: nil
      end

      # Duration pretends to be the numeric it wraps, so class is the check.
      def ttl_seconds(ttl)
        return duration_seconds(ttl) if duration?(ttl)
        return ttl if ttl.class == Integer && ttl >= 0
        return ttl if ttl.class == Float && ttl.finite? && ttl >= 0

        nil
      end

      def duration?(ttl)
        defined?(ActiveSupport::Duration) && ttl.class == ActiveSupport::Duration
      end

      def duration_seconds(ttl)
        seconds = ttl.to_f
        seconds if seconds.finite? && seconds >= 0
      end

      def fetch_config(id)
        config = TenantConnectionConfig.find_by(tenant_identifier: id)
        return config if config

        @mutex.synchronize { @cache.delete(id) }
        # id passed acceptable_tenant_identifier?, so it may be echoed.
        raise UnknownTenantError, "unknown tenant #{id}"
      end

      def cached_adapter(id, signature, reader, ttl)
        entry = @cache[id]
        return unless cache_hit?(entry, signature, reader, ttl)

        entry[:adapter]
      end

      def cache_hit?(entry, signature, reader, ttl)
        return false unless entry
        return false unless entry[:fingerprint] == signature
        return false unless reader.equal?(entry[:secret_reader])

        fresh?(entry, ttl)
      end

      def fingerprint(config)
        FINGERPRINT_ATTRIBUTES.map { |name| fingerprint_value(config.public_send(name)) }.freeze
      end

      def fingerprint_value(value)
        value.is_a?(String) ? value.dup.freeze : value
      end

      # Time.now, not a monotonic clock, so ActiveSupport travel moves it.
      def fresh?(entry, ttl)
        Time.now - entry[:built_at] < ttl
      end

      def remember(id, signature, reader, adapter)
        @cache[id] = {
          adapter: adapter,
          fingerprint: signature,
          secret_reader: reader,
          built_at: Time.now
        }
      end
    end
  end
end
