# frozen_string_literal: true

require "corvid/adapters/unsupported_operation"

module Corvid
  module Adapters
    module Ports
      # Billing and EDI operations against a clearinghouse.
      module Clearinghouse
        OPERATIONS = %i[
          submit_claim
          check_claim_status
          fetch_remittances
          check_eligibility_detailed
          search_payers
        ].freeze

        def self.port_name
          :clearinghouse
        end

        # ----------------------------------------------------------------------
        # Billing / EDI (clearinghouse adapter contract)
        # ----------------------------------------------------------------------

        # Submit an 837P/I/D claim. Returns { claim_identifier: str, status: str }
        def submit_claim(claim_data)
          raise UnsupportedOperation.new("#{self.class}#submit_claim not implemented", port: :clearinghouse, operation: :submit_claim)
        end

        # Check claim status (276/277). Returns { status: str, paid_amount: decimal,
        #   adjustment_amount: decimal, paid_date: date }
        # Optional keys: rejection_reason_token (vault token for a front-end
        # rejection reason) and denial_reason_codes (array of CARC/RARC codes,
        # e.g. ["CO-97"]).
        def check_claim_status(claim_identifier)
          raise UnsupportedOperation.new("#{self.class}#check_claim_status not implemented", port: :clearinghouse, operation: :check_claim_status)
        end

        # Fetch remittances (835 ERA). Returns array of remittance hashes:
        #   { remittance_identifier:, payer_name:, payment_date:, total_paid:,
        #     line_items: [ { claim_identifier:, paid_amount:, adjustment_amount:,
        #                     patient_responsibility:, status:, adjustment_codes: } ] }
        # A line item with status "denied" is an adjudicated denial; its
        # adjustment_codes are CARC/RARC codes. Apply with Corvid::RemittanceProcessor.
        def fetch_remittances(date_range: nil)
          raise UnsupportedOperation.new("#{self.class}#fetch_remittances not implemented", port: :clearinghouse, operation: :fetch_remittances)
        end

        # Detailed eligibility check (270/271). Returns coverage details hash.
        def check_eligibility_detailed(patient_identifier, payer_identifier)
          raise UnsupportedOperation.new("#{self.class}#check_eligibility_detailed not implemented", port: :clearinghouse, operation: :check_eligibility_detailed)
        end

        # Search payer directory. Returns array of payer hashes.
        def search_payers(query)
          raise UnsupportedOperation.new("#{self.class}#search_payers not implemented", port: :clearinghouse, operation: :search_payers)
        end
      end
    end
  end
end
