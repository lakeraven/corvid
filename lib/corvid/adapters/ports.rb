# frozen_string_literal: true

require "corvid/adapters/unsupported_operation"
require "corvid/adapters/ports/ehr"
require "corvid/adapters/ports/vault"
require "corvid/adapters/ports/claims_intake"
require "corvid/adapters/ports/clearinghouse"
require "corvid/adapters/ports/payments"
require "corvid/adapters/ports/budget"

module Corvid
  module Adapters
    # The adapter contract split into ports. Each port is a module holding the
    # operations of one concern, so an adapter can claim only the ports it
    # backs. Every operation belongs to exactly one port.
    module Ports
      ALL = {
        ehr: Ehr,
        vault: Vault,
        claims_intake: ClaimsIntake,
        clearinghouse: Clearinghouse,
        payments: Payments,
        budget: Budget
      }.freeze

      # Every operation across all ports, sorted.
      def self.operations
        ALL.values.flat_map { |port| port::OPERATIONS }.sort
      end

      # The port name (Symbol) that owns +operation+, or nil when unknown.
      def self.port_for(operation)
        ALL.each { |name, port| return name if port::OPERATIONS.include?(operation) }
        nil
      end
    end
  end
end
