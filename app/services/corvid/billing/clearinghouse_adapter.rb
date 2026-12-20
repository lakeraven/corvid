# frozen_string_literal: true

module Corvid
  module Billing
    # Boundary for submitting a claim, polling its status, and fetching
    # remittances. Concrete clearinghouse adapters are selected in private
    # configuration and are not part of this repository.
    #
    # `check_status` returns a ClaimStatusReport. A missing identifier is
    # `not_found`, and a poll that fails or returns nothing usable is
    # `unavailable` or an exception. Neither is a paid or accepted claim.
    class ClearinghouseAdapter
      # @param claim_data [Hash] claim fields the adapter submits
      # @return [Object] defined by the concrete adapter
      def submit_claim(claim_data)
        raise NotImplementedError, "#{self.class}#submit_claim not implemented"
      end

      # @param claim_identifier [String]
      # @return [ClaimStatusReport]
      def check_status(claim_identifier)
        raise NotImplementedError, "#{self.class}#check_status not implemented"
      end

      # @param date_range [Range, nil] limits which remittances are fetched
      # @return [Object] defined by the concrete adapter
      def fetch_remittance(date_range: nil)
        raise NotImplementedError, "#{self.class}#fetch_remittance not implemented"
      end
    end
  end
end
