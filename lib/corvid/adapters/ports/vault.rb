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
          store_blob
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

        # Resolve exact demographics to a vault token, or :unmatched.
        def resolve_patient(demographics)
          raise UnsupportedOperation.new("#{self.class}#resolve_patient not implemented", port: :vault, operation: :resolve_patient)
        end

        # Store opaque bytes and return a token. +kind+ names the blob type.
        # Raises ArgumentError when +bytes+ is absent or empty.
        def store_blob(kind:, bytes:)
          raise UnsupportedOperation.new("#{self.class}#store_blob not implemented", port: :vault, operation: :store_blob)
        end
      end
    end
  end
end
