# frozen_string_literal: true

module Corvid
  # Fail-closed adapter resolution. A message may name a tenant identifier,
  # an adapter type, or a secret reference. It never includes a secret value.
  class AdapterResolutionError < StandardError; end

  class UnknownTenantError < AdapterResolutionError; end

  class UnsupportedAdapterTypeError < AdapterResolutionError; end

  class AdapterConfigurationError < AdapterResolutionError; end

  class SecretUnavailableError < AdapterResolutionError; end

  # Reads a secret by reference. Implementations must not log or retain the
  # value. #inspect reveals nothing beyond the class.
  class SecretReader
    def read(_ref)
      raise NotImplementedError, "#{self.class}#read is not implemented"
    end

    def inspect
      "#<#{self.class.name}>"
    end

    # Resolves an env:ENV_NAME reference from the process environment.
    # ENV_NAME is ASCII uppercase, digits, and underscores, and starts with
    # a letter. TenantConnectionConfig validates env: references against
    # ENV_REFERENCE. A missing or blank value for a reference that matches
    # raises SecretUnavailableError and names that reference. A malformed
    # reference or another scheme raises SecretUnavailableError and does
    # not include the reference text. The resolved value is returned to the
    # caller and is not stored on the reader.
    class Env < SecretReader
      ENV_REFERENCE = /\Aenv:([A-Z][A-Z0-9_]*)\z/
      MALFORMED_REFERENCE = "secret unavailable (unsupported or malformed reference)"

      def read(ref)
        name = env_variable_name(ref)
        value = ENV[name]
        return value if present_secret?(value)

        raise secret_unavailable(ref)
      end

      private

      def env_variable_name(ref)
        match = ENV_REFERENCE.match(ref) if ref.is_a?(String)
        return match[1] if match

        raise secret_unavailable(ref)
      end

      def present_secret?(value)
        value.is_a?(String) && !value.strip.empty?
      end

      def secret_unavailable(ref)
        SecretUnavailableError.new(unavailable_message(ref))
      end

      def unavailable_message(ref)
        return "secret unavailable for #{ref}" if echo_reference?(ref)
        return MALFORMED_REFERENCE if ref.is_a?(String) && !ref.empty?

        "secret unavailable"
      end

      def echo_reference?(ref)
        ref.is_a?(String) && ENV_REFERENCE.match?(ref)
      end
    end
  end
end
