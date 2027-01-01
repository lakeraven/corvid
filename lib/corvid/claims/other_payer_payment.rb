# frozen_string_literal: true

require "money"
require "corvid/claims/validation"

module Corvid
  module Claims
    # Another payer's reported payment. payer_token is a vault token.
    # nil paid_amount means the amount was not reported; never coerced to zero.
    OtherPayerPayment = Data.define(:payer_token, :paid_amount) do
      def initialize(payer_token:, paid_amount:)
        Validation.token!(:payer_token, payer_token)
        unless paid_amount.nil? || paid_amount.is_a?(Money)
          raise ArgumentError, "paid_amount must be a Money or nil"
        end
        raise ArgumentError, "paid_amount must not be negative" if paid_amount&.negative?

        super(payer_token: Validation.frozen_string(payer_token), paid_amount: paid_amount)
      end
    end
  end
end
