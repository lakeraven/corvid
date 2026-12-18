# frozen_string_literal: true

module Corvid
  module Billing
    # In-memory status poll for tests and local runs. This is not a
    # clearinghouse connection. An identifier that was never registered is
    # `not_found`. `fail_with` makes every later `check_status` for that
    # identifier raise the given exception class or instance.
    class MockClearinghouseAdapter < ClearinghouseAdapter
      attr_reader :checked

      def initialize
        super
        @reports = {}
        @failures = {}
        @checked = []
      end

      def register_claim(claim_identifier, status:, paid_amount_cents: nil, adjustment_amount_cents: nil, paid_date: nil, reason: nil)
        @reports[claim_identifier] = ClaimStatusReport.found(
          status: status,
          paid_amount_cents: paid_amount_cents,
          adjustment_amount_cents: adjustment_amount_cents,
          paid_date: paid_date,
          reason: reason
        )
      end

      def fail_with(claim_identifier, error)
        @failures[claim_identifier] = error
      end

      def check_status(claim_identifier)
        @checked << claim_identifier
        failure = @failures[claim_identifier]
        raise failure if failure

        @reports[claim_identifier] || ClaimStatusReport.not_found
      end
    end
  end
end
