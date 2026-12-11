# frozen_string_literal: true

module Corvid
  # Resolves one tenant's adapter from TenantConnectionConfig.
  # Every resolve reloads that row. A cache hit requires the same config id
  # and updated_at, and a built_at inside adapter_router_ttl. A failed build
  # is not stored. This process drops an entry when the config row commits;
  # other processes see the new row on their next resolve, or when the TTL
  # expires. Resolve never consults Corvid.adapter.
  module AdapterRouter
    @mutex = Mutex.new
    @cache = {}

    class << self
      def resolve(tenant_identifier)
        id = require_tenant_identifier!(tenant_identifier)
        refuse_cross_tenant!(id)
        @mutex.synchronize { resolve_cached(id) }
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
        if tenant_identifier.is_a?(String) && !tenant_identifier.strip.empty?
          tenant_identifier
        else
          raise UnknownTenantError, "unknown tenant"
        end
      end

      def refuse_cross_tenant!(tenant_identifier)
        ambient = TenantContext.current_tenant_identifier
        return if ambient.blank? || ambient == tenant_identifier

        raise CrossTenantAccessError,
          "tenant #{ambient} cannot resolve tenant #{tenant_identifier}"
      end

      def resolve_cached(id)
        config = fetch_config(id)
        cached = usable_cache(id, config)
        return cached if cached

        store_built(id, config, AdapterFactory.build(config))
      end

      def fetch_config(id)
        config = TenantConnectionConfig.find_by(tenant_identifier: id)
        return config if config

        @cache.delete(id)
        raise UnknownTenantError, "unknown tenant #{id}"
      end

      def usable_cache(id, config)
        entry = @cache[id]
        return unless entry
        return unless entry[:config_id] == config.id
        return unless entry[:config_updated_at] == config.updated_at
        return unless within_ttl?(entry)

        entry[:adapter]
      end

      # Time.now, not a monotonic clock, so ActiveSupport travel moves it.
      def within_ttl?(entry)
        Time.now - entry[:built_at] < Corvid.configuration.adapter_router_ttl
      end

      def store_built(id, config, adapter)
        @cache[id] = {
          adapter: adapter,
          config_id: config.id,
          config_updated_at: config.updated_at,
          built_at: Time.now
        }
        adapter
      end
    end
  end
end
