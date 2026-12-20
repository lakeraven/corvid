# frozen_string_literal: true

require "corvid/adapters/unsupported_operation"

module Corvid
  module Adapters
    module Ports
      # Patient payment processing.
      module Payments
        OPERATIONS = %i[
          process_payment
          refund_payment
        ].freeze

        def self.port_name
          :payments
        end

        # Process a payment. Returns { payment_identifier: str, status: str }
        def process_payment(amount_cents:, patient_identifier:, description:)
          raise UnsupportedOperation.new("#{self.class}#process_payment not implemented", port: :payments, operation: :process_payment)
        end

        # Refund a payment. Returns { refund_identifier: str, status: str }
        def refund_payment(payment_identifier)
          raise UnsupportedOperation.new("#{self.class}#refund_payment not implemented", port: :payments, operation: :refund_payment)
        end
      end
    end
  end
end
