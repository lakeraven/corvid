# frozen_string_literal: true

module Corvid
  # Builds a Corvid::Adapters::Base from a TenantConnectionConfig.
  # fhir and mock are built in. rpms_direct and rpms_connector are registered
  # by the host or a private repo.
  #
  # Messages name the tenant identifier and the adapter type only. A
  # StandardError from secret_reader.read, eager or from the fhir token
  # source, becomes SecretUnavailableError. The new error is raised with
  # cause: nil, so the original message is not kept and is not chained.
  # A SecretUnavailableError the reader raises itself passes through
  # unchanged. A StandardError from FhirAdapter.new or a registered builder
  # becomes AdapterConfigurationError the same way. A secret_reader that is
  # nil or does not respond to read is AdapterConfigurationError.
  #
  # A fhir endpoint must be an absolute https URI with a host and no
  # userinfo, query, or fragment. Unsaved configs are checked here too.
  # The token source captures secret_ref as a frozen String at build time.
  # mock is built only when Rails is defined and Rails.env is development
  # or test. Production, staging, and a process without Rails refuse it.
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

      def build(config, secret_reader: Corvid.configuration.secret_reader)
        require_reader!(secret_reader, config)
        dispatch(config, secret_reader)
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
        secret_ref = frozen_secret_ref(config)
        # Own frame: the lambda must not close over the value read here.
        read_secret(reader, secret_ref, config)
        construct_fhir(config, reader, secret_ref)
      end

      def require_fhir!(config)
        return if fhir_ready?(config)

        raise_configuration_error(config)
      end

      def fhir_ready?(config)
        TenantConnectionConfig.acceptable_https_endpoint?(config.endpoint) &&
          present_secret?(config.secret_ref)
      end

      def frozen_secret_ref(config)
        config.secret_ref.dup.freeze
      end

      def construct_fhir(config, reader, secret_ref)
        Adapters::FhirAdapter.new(
          base_url: config.endpoint,
          token_source: token_source_for(reader, secret_ref, config)
        )
      rescue StandardError
        raise_configuration_error(config)
      end

      def token_source_for(reader, secret_ref, config)
        -> { read_secret(reader, secret_ref, config) }
      end

      # The reference is the string captured at build time, not config.
      def read_secret(reader, secret_ref, config)
        require_reader!(reader, config)
        failed, value = read_reference(reader, secret_ref)
        raise_secret_unavailable(config) if failed || !present_secret?(value)

        value
      end

      def read_reference(reader, secret_ref)
        [ false, reader.read(secret_ref) ]
      rescue SecretUnavailableError
        raise
      rescue StandardError
        [ true, nil ]
      end

      def require_reader!(reader, config)
        return if reader.respond_to?(:read)

        raise_configuration_error(config)
      end

      def present_secret?(value)
        value.is_a?(String) && !value.strip.empty?
      end

      def build_mock(config)
        raise_configuration_error(config, "is refused outside development and test") unless mock_allowed?

        Adapters::MockAdapter.new
      end

      # Fail closed. A broken env check refuses mock rather than allowing it.
      def mock_allowed?
        rails_development_or_test?
      rescue StandardError
        false
      end

      def rails_development_or_test?
        return false unless defined?(Rails)
        return false unless Rails.respond_to?(:env)

        env = Rails.env
        env.development? || env.test?
      end

      def build_registered(config, reader)
        builder = registered_builder(config)
        failed, adapter = invoke_builder(builder, config, reader)
        raise_configuration_error(config) if failed || !adapter.is_a?(Adapters::Base)

        adapter
      end

      def registered_builder(config)
        builder = @mutex.synchronize { @builders[config.adapter_type] }
        return builder if builder

        raise UnsupportedAdapterTypeError, problem(config, "is not supported")
      end

      def invoke_builder(builder, config, reader)
        [ false, builder.call(config, reader) ]
      rescue StandardError
        [ true, nil ]
      end

      def raise_configuration_error(config, detail = "is not configured")
        raise AdapterConfigurationError, problem(config, detail), cause: nil
      end

      def raise_secret_unavailable(config)
        raise SecretUnavailableError, problem(config, "secret is unavailable"), cause: nil
      end

      def problem(config, detail)
        "tenant #{config.tenant_identifier} adapter #{config.adapter_type} #{detail}"
      end
    end
  end
end
