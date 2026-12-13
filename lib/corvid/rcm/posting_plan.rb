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
    # (amounts not determinable, reversal sign ambiguous).
    UnbalancedClaim = Data.define(:claim_identifier, :payer_control_number, :reason, :difference)

    # Turns a Remittance into posting entries. Every amount on a balanced claim
    # is posted exactly once; a claim the plan cannot account for gets no
    # entries at all and is reported in `unbalanced` instead. Nothing is
    # guessed: an amount that is not a finite BigDecimal is never coerced, and
    # a group code that is not an exact match is posted as :unclassified.
    class PostingPlan
      # Exact string match only. "co" or nil is not CO; OA is deliberately
      # absent because "other adjustment" says nothing about who bears it.
      GROUP_KINDS = {
        "CO" => :contractual_adjustment,
        "PR" => :patient_responsibility,
        "OI" => :other_payer,
        "PI" => :payer_initiated_reduction
      }.freeze

      ZERO = BigDecimal("0")

      attr_reader :entries, :unbalanced

      def self.from(remittance)
        raise ArgumentError, "remittance is required" if remittance.nil?

        new(Array(remittance.claims))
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

      def services(clm)
        Array(clm.services)
      end

      def claim_adjustments(clm)
        Array(clm.adjustments)
      end

      def all_adjustments(clm)
        claim_adjustments(clm) + services(clm).flat_map { |svc| Array(svc.adjustments) }
      end

      def all_amounts(clm)
        [ clm.billed_amount, clm.paid_amount ] +
          services(clm).flat_map { |svc| [ svc.billed_amount, svc.paid_amount ] } +
          all_adjustments(clm).map(&:amount)
      end

      def determinable?(amount)
        amount.instance_of?(BigDecimal) && amount.finite?
      end

      def sum(adjustments)
        adjustments.sum(ZERO, &:amount)
      end

      # Checks run in a fixed order and the first failure wins, so a claim is
      # reported once, with the most fundamental reason.
      def refusal_for(clm)
        amounts = all_amounts(clm)
        return refuse(clm, :amount_not_determinable) unless amounts.all? { |amt| determinable?(amt) }
        # A reversal arrives as positive amounts we negate. If any is already
        # negative we cannot tell whether the payer pre-negated, so we stop.
        return refuse(clm, :reversal_sign_ambiguous) if clm.reversal? && amounts.any?(&:negative?)

        balance_refusal(clm)
      end

      def balance_refusal(clm)
        claim_diff = clm.billed_amount - clm.paid_amount - sum(all_adjustments(clm))
        return refuse(clm, :claim_does_not_balance, claim_diff) unless claim_diff.zero?

        services(clm).each do |svc|
          line_diff = svc.billed_amount - svc.paid_amount - sum(Array(svc.adjustments))
          return refuse(clm, :service_line_does_not_balance, line_diff) unless line_diff.zero?
        end
        return nil if services(clm).empty?

        sum_diff = clm.billed_amount - services(clm).sum(ZERO, &:billed_amount)
        refuse(clm, :service_lines_do_not_sum_to_claim, sum_diff) unless sum_diff.zero?
      end

      def refuse(clm, reason, difference = nil)
        UnbalancedClaim.new(
          claim_identifier: clm.claim_identifier, payer_control_number: clm.payer_control_number,
          reason: reason, difference: difference
        )
      end

      def entries_for(clm)
        reversal = clm.reversal?
        build = lambda do |kind, amount, adj = nil, line = nil|
          PostingEntry.new(
            claim_identifier: clm.claim_identifier, payer_control_number: clm.payer_control_number,
            kind: reversal ? :reversal : kind, amount: reversal ? -amount : amount,
            group_code: adj&.group_code, reason_code: adj&.reason_code, service_line: line
          )
        end
        adjustment_entry = lambda do |adj, line = nil|
          build.call(GROUP_KINDS.fetch(adj.group_code, :unclassified), adj.amount, adj, line)
        end

        list = [ build.call(:payer_payment, clm.paid_amount) ]
        claim_adjustments(clm).each { |adj| list << adjustment_entry.call(adj) }
        services(clm).each do |svc|
          line = ServiceLine.new(procedure_code: svc.procedure_code, serviced_date: svc.serviced_date)
          Array(svc.adjustments).each { |adj| list << adjustment_entry.call(adj, line) }
        end
        list
      end
    end
  end
end
