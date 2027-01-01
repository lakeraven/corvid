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

    module_function

    def vault?(adapter)
      return false if adapter.nil?
      return false unless adapter.respond_to?(:resolve_patient)

      adapter.method(:resolve_patient).owner != Adapters::Ports::Vault
    end

    def require_vault!(adapter)
      raise NoVaultError, "no vault configured" unless vault?(adapter)
    end

    def resolve(adapter, facility:, local_id:)
      require_vault!(adapter)
      answer = call_vault(adapter, facility: facility, local_id: local_id)
      validate_token!(answer, local_id)
      answer
    end

    def call_vault(adapter, facility:, local_id:)
      adapter.resolve_patient(facility: facility, local_id: local_id)
    rescue Adapters::UnsupportedOperation
      raise NoVaultError, "no vault configured"
    rescue StandardError
      raise VaultError.new("vault could not resolve patient"), cause: nil
    end

    def validate_token!(answer, local_id)
      return if answer.nil?
      raise VaultError, "vault returned an invalid patient token" unless valid_token?(answer, local_id)
    end

    def valid_token?(answer, local_id)
      return false unless answer.is_a?(String) && answer.start_with?("pt_")

      remainder = answer[3..]
      remainder && !remainder.empty? && remainder != local_id.to_s
    end
  end
end
