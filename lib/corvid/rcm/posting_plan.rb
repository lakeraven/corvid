# frozen_string_literal: true

require "bigdecimal"

module Corvid
  module Rcm
    # One ledger-neutral posting line derived from an 835. `service_line` is nil
    # for claim-level entries (the CLP04 payment and claim-level CAS).
    PostingEntry = Data.define(
      :claim_identifier, :payer_control_number, :kind, :amount,
      :group_code, :reason_code, :service_line
    )

    # The SVC line an adjustment entry belongs to.
    ServiceLine = Data.define(:procedure_code, :serviced_date)

    # A claim the plan refused to post. `difference` is the exact amount the
    # remittance fails to explain, or nil when no meaningful number exists
    # (claim or amounts not determinable, reversal sign ambiguous, negative
    # amount outside a reversal).
    UnbalancedClaim = Data.define(:claim_identifier, :payer_control_number, :reason, :difference)

    # Turns a Remittance into posting entries. Every amount on a balanced claim
    # is posted exactly once; a claim the plan cannot account for gets no
    # entries at all and is reported in `unbalanced` instead. Nothing is
    # guessed: an amount that is not a finite BigDecimal is never coerced, and
    # a group code that is not an exact match is posted as :unclassified.
    #
    # Reversals: a claim whose CLP02 status is exactly "22" arrives with its
    # amounts already negated by the payer (X12 005010X221A1). Those amounts
    # are posted as sent, never negated again, and every entry of the claim is
    # of kind :reversal. A reversal carrying any amount > 0 is refused, since
    # the plan cannot tell an original from a mislabelled correction.
    #
    # Refusal reasons, checked per claim in this order (the first wins):
    #   :claim_not_determinable            - identifier, status code, or the
    #     shape of services/adjustments/reason codes cannot be read (nil diff)
    #   :amount_not_determinable           - an amount is not a finite BigDecimal (nil diff)
    #   :reversal_sign_ambiguous           - a "22" claim with an amount > 0 (nil diff)
    #   :negative_amount_not_reversal      - a claim whose status is not "22" with a
    #     negative billed or paid amount on the claim or a service line; CAS
    #     amounts may be negative and are posted as sent (nil diff)
    #   :claim_does_not_balance            - billed - paid - all CAS != 0
    #   :service_line_does_not_balance     - a line's billed - paid - CAS != 0
    #   :service_lines_do_not_sum_to_claim - lines' billed != claim billed
    #
    # A remittance that is nil, has no `claims` Array, or holds anything but
    # RemittanceClaim values raises ArgumentError rather than yielding an
    # empty, clean-looking plan.
    class PostingPlan
      # Exact string match only. "co" or nil is not CO. OA maps to :other_payer
      # by owner decision; OI is not an X12 5010 CAS group code and, like any
      # other unmatched code, is :unclassified.
      GROUP_KINDS = {
        "CO" => :contractual_adjustment,
        "PR" => :patient_responsibility,
        "OA" => :other_payer,
        "PI" => :payer_initiated_reduction
      }.freeze

      REVERSAL_STATUS = "22"
      STATUS_FORMAT = /\A[1-9][0-9]*\z/
      ZERO = BigDecimal("0")

      attr_reader :entries, :unbalanced

      def self.from(remittance)
        raise ArgumentError, "remittance is required" if remittance.nil?
        raise ArgumentError, "remittance must respond to claims" unless remittance.respond_to?(:claims)

        claims = remittance.claims
        raise ArgumentError, "remittance claims must be an Array" unless claims.instance_of?(Array)
        unless claims.all? { |clm| clm.instance_of?(RemittanceClaim) }
          raise ArgumentError, "every remittance claim must be a RemittanceClaim"
        end

        new(claims)
      end

      def initialize(claims)
        entries = []
        unbalanced = []
        claims.each do |clm|
          refusal = refusal_for(clm)
          if refusal
            unbalanced << refusal
          else
            entries.concat(entries_for(clm))
          end
        end
        @entries = entries.freeze
        @unbalanced = unbalanced.freeze
      end

      def to_a
        entries
      end

      private

      def reversal?(clm)
        clm.status_code == REVERSAL_STATUS
      end

      # Only called once the claim's shape has been validated.
      def all_adjustments(clm)
        clm.adjustments + clm.services.flat_map(&:adjustments)
      end

      def all_amounts(clm)
        [ clm.billed_amount, clm.paid_amount ] +
          clm.services.flat_map { |svc| [ svc.billed_amount, svc.paid_amount ] } +
          all_adjustments(clm).map(&:amount)
      end

      def present_string?(value)
        value.instance_of?(String) && value.match?(/\S/)
      end

      def array_of?(value, klass)
        value.instance_of?(Array) && value.all? { |item| item.instance_of?(klass) }
      end

      def adjustments_readable?(adjustments)
        array_of?(adjustments, Adjustment) && adjustments.all? { |adj| present_string?(adj.reason_code) }
      end

      def claim_determinable?(clm)
        present_string?(clm.claim_identifier) &&
          clm.status_code.instance_of?(String) && clm.status_code.match?(STATUS_FORMAT) &&
          array_of?(clm.services, RemittanceService) &&
          adjustments_readable?(clm.adjustments) &&
          clm.services.all? { |svc| adjustments_readable?(svc.adjustments) }
      end

      def determinable?(amount)
        amount.instance_of?(BigDecimal) && amount.finite?
      end

      # Claim and service-line billed/paid only; CAS amounts are not checked.
      def billed_or_paid_negative?(clm)
        amounts = [ clm.billed_amount, clm.paid_amount ] +
                  clm.services.flat_map { |svc| [ svc.billed_amount, svc.paid_amount ] }
        amounts.any?(&:negative?)
      end

      def sum(adjustments)
        adjustments.sum(ZERO, &:amount)
      end

      # Checks run in a fixed order and the first failure wins, so a claim is
      # reported once, with the most fundamental reason.
      def refusal_for(clm)
        return refuse(clm, :claim_not_determinable) unless claim_determinable?(clm)

        amounts = all_amounts(clm)
        return refuse(clm, :amount_not_determinable) unless amounts.all? { |amt| determinable?(amt) }
        # A conformant reversal is pre-negated by the payer; any amount above
        # zero means we cannot tell which sign convention was used.
        return refuse(clm, :reversal_sign_ambiguous) if reversal?(clm) && amounts.any?(&:positive?)
        # Only a "22" reversal may carry negative billed or paid amounts.
        return refuse(clm, :negative_amount_not_reversal) if !reversal?(clm) && billed_or_paid_negative?(clm)

        balance_refusal(clm)
      end

      def balance_refusal(clm)
        claim_diff = clm.billed_amount - clm.paid_amount - sum(all_adjustments(clm))
        return refuse(clm, :claim_does_not_balance, claim_diff) unless claim_diff.zero?

        clm.services.each do |svc|
          line_diff = svc.billed_amount - svc.paid_amount - sum(svc.adjustments)
          return refuse(clm, :service_line_does_not_balance, line_diff) unless line_diff.zero?
        end
        return nil if clm.services.empty?

        sum_diff = clm.billed_amount - clm.services.sum(ZERO, &:billed_amount)
        refuse(clm, :service_lines_do_not_sum_to_claim, sum_diff) unless sum_diff.zero?
      end

      def refuse(clm, reason, difference = nil)
        UnbalancedClaim.new(
          claim_identifier: clm.claim_identifier, payer_control_number: clm.payer_control_number,
          reason: reason, difference: difference
        )
      end

      def entries_for(clm)
        reversal = reversal?(clm)
        build = lambda do |kind, amount, adj = nil, line = nil|
          PostingEntry.new(
            claim_identifier: clm.claim_identifier, payer_control_number: clm.payer_control_number,
            kind: reversal ? :reversal : kind, amount: amount,
            group_code: adj&.group_code, reason_code: adj&.reason_code, service_line: line
          )
        end
        adjustment_entry = lambda do |adj, line = nil|
          build.call(GROUP_KINDS.fetch(adj.group_code, :unclassified), adj.amount, adj, line)
        end

        list = [ build.call(:payer_payment, clm.paid_amount) ]
        clm.adjustments.each { |adj| list << adjustment_entry.call(adj) }
        clm.services.each do |svc|
          line = ServiceLine.new(procedure_code: svc.procedure_code, serviced_date: svc.serviced_date)
          svc.adjustments.each { |adj| list << adjustment_entry.call(adj, line) }
        end
        list
      end
    end
  end
end
