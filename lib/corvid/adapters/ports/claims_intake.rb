# frozen_string_literal: true

require "corvid/adapters/unsupported_operation"

module Corvid
  module Adapters
    module Ports
      # Payer-side inbound claims. Identifying fields arrive as vault tokens.
      module ClaimsIntake
        OPERATIONS = %i[
          fetch_inbound_claims
          send_acknowledgment
          send_remittance
        ].freeze

        def self.port_name
          :claims_intake
        end

        # Fetch inbound claims received on or after +since+ (a Date), or
        # every available claim when +since+ is nil.
        def fetch_inbound_claims(since: nil)
          raise UnsupportedOperation.new(
            "#{self.class}#fetch_inbound_claims not implemented",
            port: :claims_intake,
            operation: :fetch_inbound_claims
          )
        end

        def send_acknowledgment(claim, result)
          raise UnsupportedOperation.new(
            "#{self.class}#send_acknowledgment not implemented",
            port: :claims_intake,
            operation: :send_acknowledgment
          )
        end

        def send_remittance(batch)
          raise UnsupportedOperation.new(
            "#{self.class}#send_remittance not implemented",
            port: :claims_intake,
            operation: :send_remittance
          )
        end
      end
    end
  end
end
