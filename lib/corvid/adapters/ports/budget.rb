# frozen_string_literal: true

require "corvid/adapters/unsupported_operation"

module Corvid
  module Adapters
    module Ports
      # Purchased/referred-care budget and obligation operations.
      module Budget
        OPERATIONS = %i[
          get_budget_summary
          create_obligation
          get_obligation_summary
          get_outstanding_obligations
          get_obligations
          release_obligation
          get_obligation
          get_obligation_by_referral
          record_payment
          get_payments
          update_obligation_status
        ].freeze

        def self.port_name
          :budget
        end

        # ----------------------------------------------------------------------
        # Budget
        # ----------------------------------------------------------------------

        def get_budget_summary(facility_identifier: nil)
          raise UnsupportedOperation.new("#{self.class}#get_budget_summary not implemented", port: :budget, operation: :get_budget_summary)
        end

        def create_obligation(referral_identifier, amount, params = {})
          raise UnsupportedOperation.new("#{self.class}#create_obligation not implemented", port: :budget, operation: :create_obligation)
        end

        # Reporting reads default to empty/zero so adapters that don't support
        # reporting degrade gracefully.
        def get_obligation_summary(fiscal_year: nil)
          {}
        end

        def get_outstanding_obligations(fiscal_year: nil)
          []
        end

        def get_obligations(fiscal_year: nil)
          []
        end

        def release_obligation(obligation_id)
          raise UnsupportedOperation.new("#{self.class}#release_obligation not implemented", port: :budget, operation: :release_obligation)
        end

        def get_obligation(obligation_id)
          nil
        end

        def get_obligation_by_referral(referral_identifier)
          nil
        end

        def record_payment(obligation_id:, amount:, payment_date: nil, check_number: nil, vendor_id: nil)
          raise UnsupportedOperation.new("#{self.class}#record_payment not implemented", port: :budget, operation: :record_payment)
        end

        def get_payments(obligation_id:)
          []
        end

        def update_obligation_status(obligation_id, status:)
          raise UnsupportedOperation.new("#{self.class}#update_obligation_status not implemented", port: :budget, operation: :update_obligation_status)
        end
      end
    end
  end
end
