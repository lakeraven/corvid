# frozen_string_literal: true

require "corvid/adapters/unsupported_operation"

module Corvid
  module Adapters
    module Ports
      # Free-text storage and dereference (ADR 0003).
      module Vault
        OPERATIONS = %i[
          store_text
          fetch_text
          dereference
          dereference_many
          resolve_patient
        ].freeze

        def self.port_name
          :vault
        end

        # ----------------------------------------------------------------------
        # Vault: free-text storage and dereference (ADR 0003)
        # ----------------------------------------------------------------------

        # Store free text in the vault, return an opaque token (e.g. nt_01HK8B...).
        # +kind+ is a symbol like :note, :rationale, :reason, :conditions.
        def store_text(case_token:, kind:, text:)
          raise UnsupportedOperation.new("#{self.class}#store_text not implemented", port: :vault, operation: :store_text)
        end

        # Retrieve text by token. Returns a string or nil.
        def fetch_text(text_token)
          raise UnsupportedOperation.new("#{self.class}#fetch_text not implemented", port: :vault, operation: :fetch_text)
        end

        # Dereference a single token to its underlying record.
        # Returns a hash of PHI for in-memory display use.
        def dereference(token)
          raise UnsupportedOperation.new("#{self.class}#dereference not implemented", port: :vault, operation: :dereference)
        end

        # Batch dereference. Returns { token => record_hash }.
        def dereference_many(tokens)
          raise UnsupportedOperation.new("#{self.class}#dereference_many not implemented", port: :vault, operation: :dereference_many)
        end

        # Resolve a facility-local patient id to a vault token (ADR 0003).
        # Returns nil when the vault cannot resolve it, or a String matching
        # \Apt_[0-9A-HJKMNP-TV-Z]{26}\z whose 26 characters are not all digits
        # (a prefixed ULID). Tenant comes from Corvid::TenantContext. The token
        # is stable for the same (tenant, facility, local_id). Raising means
        # "could not determine".
        def resolve_patient(facility:, local_id:)
          raise UnsupportedOperation.new("#{self.class}#resolve_patient not implemented", port: :vault, operation: :resolve_patient)
        end
      end
    end
  end
end
