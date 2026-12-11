# frozen_string_literal: true

module Corvid
  # Builds a Corvid::Adapters::Base from a TenantConnectionConfig.
  # fhir and mock are built in. rpms_direct and rpms_connector are registered
  # by the host or a private repo. Error messages name the tenant identifier
  # and the adapter type only.
  class AdapterFactory
    REGISTRABLE_TYPES = %w[rpms_direct rpms_connector].freeze

    @mutex = Mutex.new
    @builders = {}

    class << self
      def register(type, &block)
        raise ArgumentError, "cannot register adapter type #{type}" unless registrable?(type)
        raise ArgumentError, "a builder block is required" if block.nil?

        @mutex.synchronize { @builders[type] = block }
      end

      def unregister(type)
        @mutex.synchronize { @builders.delete(type) }
      end

      def build(config, secret_reader: nil)
        reader = secret_reader || Corvid.configuration.secret_reader
        dispatch(config, reader)
      end

      private

      def registrable?(type)
        REGISTRABLE_TYPES.include?(type)
      end

      def dispatch(config, reader)
        case config.adapter_type
        when "fhir" then build_fhir(config, reader)
        when "mock" then build_mock(config)
        when "rpms_direct", "rpms_connector" then build_registered(config, reader)
        else raise UnsupportedAdapterTypeError, problem(config, "is not supported")
        end
      end

      def build_fhir(config, reader)
        require_fhir!(config)
        # Own frame: the token lambda must not close over the eager value.
        confirm_secret!(reader, config)
        Adapters::FhirAdapter.new(
          base_url: config.endpoint,
          token_source: token_source_for(reader, config)
        )
      end

      def require_fhir!(config)
        return if config.endpoint.present? && config.secret_ref.present?

        raise AdapterConfigurationError, problem(config, "is not configured")
      end

      def confirm_secret!(reader, config)
        read_secret(reader, config)
        nil
      end

      def token_source_for(reader, config)
        -> { read_secret(reader, config) }
      end

      def read_secret(reader, config)
        value = reader.read(config.secret_ref)
        return value if present_secret?(value)

        raise SecretUnavailableError, problem(config, "secret is unavailable")
      end

      def present_secret?(value)
        value.is_a?(String) && !value.strip.empty?
      end

      def build_mock(config)
        if mock_refused?
          raise AdapterConfigurationError, problem(config, "is refused in production")
        end

        Adapters::MockAdapter.new
      end

      def mock_refused?
        defined?(Rails) && Rails.respond_to?(:env) && Rails.env.production?
      end

      def build_registered(config, reader)
        builder = @mutex.synchronize { @builders[config.adapter_type] }
        raise UnsupportedAdapterTypeError, problem(config, "is not supported") unless builder

        adapter = builder.call(config, reader)
        return adapter if adapter.is_a?(Adapters::Base)

        raise AdapterConfigurationError, problem(config, "is not configured")
      end

      def problem(config, detail)
        "tenant #{config.tenant_identifier} adapter #{config.adapter_type} #{detail}"
      end
    end
  end
end
