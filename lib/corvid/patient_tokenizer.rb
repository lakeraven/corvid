# frozen_string_literal: true

require "corvid/adapters/unsupported_operation"
require "corvid/adapters/ports/vault"

module Corvid
  # Shared vault checks, token validation, and error sanitising for PRC
  # import and the patient-reference migration. Absence of a vault is never
  # a successful empty token.
  module PatientTokenizer
    class NoVaultError < StandardError; end
    class VaultError < StandardError; end

    # ADR 0003 prefixed ULID: pt_ plus 26 Crockford characters.
    TOKEN_PATTERN = /\Apt_[0-9A-HJKMNP-TV-Z]{26}\z/

    module_function

    def vault?(adapter)
      return false if adapter.nil?
      return false unless adapter.respond_to?(:resolve_patient)

      adapter.method(:resolve_patient).owner != Adapters::Ports::Vault
    end

    def require_vault!(adapter)
      raise NoVaultError, "no vault configured" unless vault?(adapter)
    end

    def normalize(value)
      value.to_s.sub(/\A[[:space:]\0]+/, "").sub(/[[:space:]\0]+\z/, "")
    end

    def resolve(adapter, facility:, local_id:)
      require_vault!(adapter)
      answer = call_vault(adapter, facility: normalize(facility), local_id: normalize(local_id))
      validate_token!(answer)
      answer
    end

    def call_vault(adapter, facility:, local_id:)
      adapter.resolve_patient(facility: facility, local_id: local_id)
    rescue Adapters::UnsupportedOperation
      raise NoVaultError, "no vault configured"
    rescue StandardError
      raise VaultError.new("vault could not resolve patient"), cause: nil
    end

    def validate_token!(answer)
      return if answer.nil?
      raise VaultError, "vault returned an invalid patient token" unless token?(answer)
    end

    def token?(value)
      return false unless value.is_a?(String) && TOKEN_PATTERN.match?(value)

      remainder = value.delete_prefix("pt_")
      remainder !~ /\A\d+\z/
    end
  end
end
