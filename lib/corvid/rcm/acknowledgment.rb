# frozen_string_literal: true

module Corvid
  module Rcm
    # A REJECTION is not a DENIAL. Phase 0 keeps the two vocabularies in
    # separate files so nothing can quietly blur them:
    #
    #   REJECTION (this file) — the claim was refused at the front door by the
    #     clearinghouse or the payer's intake edits (999 syntax acknowledgment,
    #     277CA claim acknowledgment). It was NEVER ADJUDICATED. There is no
    #     payment decision to appeal. The only correct response is
    #     fix-and-resubmit, and the claim is still "unbilled" for aging.
    #
    #   DENIAL (see remittance.rb) — the payer adjudicated the claim and
    #     refused payment on the 835. It carries CARC/RARC codes, it is a
    #     payment decision, and the response is appeal or write-off.
    #
    # Treating a rejection as a denial is the classic way a book of business
    # silently ages out past timely filing: the claim is sitting in an appeals
    # queue that has nothing to appeal, while the filing clock runs.
    #
    # A payer-level 277CA can arrive hours or days after the clearinghouse has
    # already accepted the claim. That later answer is still a REJECTION: the
    # claim was never adjudicated, and the response is still fix-and-resubmit.

    # One intake edit. On a 999 this is the IK3/IK4 segment pair; on a 277CA it
    # is the STC status composite. Both collapse to the same shape: a code, a
    # human-readable description, and the element at fault.
    AcknowledgmentEdit = Data.define(:code, :description, :element, :level) do
      def initialize(code:, description:, element: nil, level: "claim")
        super
      end

      def to_s
        element ? "#{code}: #{description} (#{element})" : "#{code}: #{description}"
      end
    end

    ACKNOWLEDGMENT_OUTCOMES = %i[accepted rejected].freeze

    # The response to a claim submission — 999 and/or 277CA collapsed into one
    # answer to "did this claim get in the door?".
    #
    # `raw_reference` is an optional handle for the transport's own copy of
    # this acknowledgment (a file name, a vendor message id). It defaults to
    # nil so existing callers keep working. It is not a patient identifier.
    #
    # `edits` is stored as a frozen copy of the given list, so the caller's
    # array and this acknowledgment do not share a list either side can clear.
    # The identity strings (`claim_identifier`, `trace_number`,
    # `transaction_set`, `raw_reference`) are stored the same way: a frozen
    # copy, so a caller changing its own String cannot rewrite what was
    # recorded. `received_at` is included: a Time is stored as a frozen copy.
    # Nobody holding the acknowledgment can change any of these. The caller's
    # own String or Time is never frozen. Any other value (such as nil)
    # passes through unchanged.
    Acknowledgment = Data.define(
      :claim_identifier,
      :trace_number,
      :outcome,
      :transaction_set,
      :received_at,
      :edits,
      :raw_reference
    ) do
      def initialize(claim_identifier:, trace_number:, outcome:,
                     transaction_set: "277CA", received_at: nil, edits: [],
                     raw_reference: nil)
        unless ACKNOWLEDGMENT_OUTCOMES.include?(outcome)
          raise ArgumentError, "unknown acknowledgment outcome #{outcome.inspect}"
        end

        super(
          claim_identifier: owned_string(claim_identifier),
          trace_number: owned_string(trace_number),
          outcome: outcome,
          transaction_set: owned_string(transaction_set),
          received_at: received_at.is_a?(Time) ? received_at.dup.freeze : received_at,
          edits: Array(edits).dup.freeze,
          raw_reference: owned_string(raw_reference)
        )
      end

      def accepted?
        outcome == :accepted
      end

      # A rejected claim was never adjudicated. `denied?` deliberately does not
      # exist on this type.
      def rejected?
        outcome == :rejected
      end

      # What a human is supposed to do next. A rejection is always
      # fix-and-resubmit — never appeal.
      def disposition
        rejected? ? :fix_and_resubmit : :awaiting_adjudication
      end

      def work_queue
        rejected? ? :claim_rework : nil
      end

      def reasons
        Array(edits).map(&:to_s)
      end

      private

      def owned_string(value)
        value.is_a?(String) ? value.dup.freeze : value
      end
    end
  end
end
