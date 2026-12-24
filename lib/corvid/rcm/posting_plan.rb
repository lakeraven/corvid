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
    # (claim or amounts not determinable, claim not unique, status not
    # postable, reversal sign ambiguous, negative amount outside a reversal,
    # related claim refused).
    UnbalancedClaim = Data.define(:claim_identifier, :payer_control_number, :reason, :difference)

    # Turns a Remittance into posting entries. Every amount on a balanced claim
    # is posted exactly once; a claim the plan cannot account for gets no
    # entries at all and is reported in `unbalanced` instead. Nothing is
    # guessed: an amount that is not a finite BigDecimal is never coerced, and
    # a group code that is not an exact match is posted as :unclassified.
    # Entries and refusals hold frozen copies of the caller's strings, so a
    # later change to those strings does not change the plan.
    #
    # Reversals: a claim whose CLP02 status is exactly "22" arrives with its
    # amounts already negated by the payer (X12 005010X221A1). Those amounts
    # are posted as sent, never negated again, and every entry of the claim is
    # of kind :reversal. A reversal carrying any amount > 0 is refused, since
    # the plan cannot tell an original from a mislabelled correction.
    #
    # Refusal reasons, checked per claim in this order (the first wins):
    #   :claim_not_determinable            - identifier, payer control number,
    #     status code, or the shape of services/adjustments/reason codes cannot
    #     be read (nil diff)
    #   :claim_not_unique                  - among determinable claims, the exact
    #     (claim_identifier, payer_control_number) pair occurs more than once in
    #     the remittance; every claim sharing it is refused (nil diff)
    #   :claim_status_not_postable         - a well-formed CLP02 status that is
    #     not in POSTABLE_STATUSES (nil diff)
    #   :amount_not_determinable           - an amount is not a finite BigDecimal (nil diff)
    #   :reversal_sign_ambiguous           - a "22" claim with an amount > 0 (nil diff)
    #   :negative_amount_not_reversal      - a claim whose status is not "22" with a
    #     negative billed or paid amount on the claim or a service line; CAS
    #     amounts may be negative and are posted as sent (nil diff)
    #   :claim_does_not_balance            - billed - paid - all CAS != 0
    #   :service_line_does_not_balance     - a line's billed - paid - CAS != 0
    #   :service_lines_do_not_sum_to_claim - lines' billed != claim billed
    #
    # Hold rule, applied after every claim's own checks:
    #   :related_claim_refused             - a claim that passed all of the
    #     checks above shares its claim identifier with a claim refused for its
    #     own reason (nil diff). Two CLP loops with one CLP01 belong together (a
    #     reversal and its correction), so half of the pair is never posted.
    #     Only a refused claim whose identifier is a present, validly encoded
    #     String holds others, and only by exact String equality; a claim
    #     refused for its own reason keeps that reason and difference.
    #   `unbalanced` stays in claim order, one row per refused claim.
    #
    # A String whose bytes are not valid in its encoding is unreadable: the
    # claim is :claim_not_determinable, and nothing raises.
    #
    # A remittance that is nil, has no `claims` Array, or holds anything but
    # RemittanceClaim values raises ArgumentError rather than yielding an
    # empty, clean-looking plan. An empty `claims` Array is a readable
    # remittance with nothing in it and yields an empty plan. A plan is only
    # built through `from`; `new` is private.
    #
    # Checking BPR02 (the total payment) against the sum of CLP04 is the
    # remittance reader's job, not this class's.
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

      # X12 005010X221A1 CLP02 claim statuses that carry money to post.
      # Every other well-formed status is refused as :claim_status_not_postable.
      POSTABLE_STATUSES = [
        "1",  # Processed as Primary
        "2",  # Processed as Secondary
        "3",  # Processed as Tertiary
        "4",  # Denied
        "19", # Processed as Primary, Forwarded to Additional Payer(s)
        "20", # Processed as Secondary, Forwarded to Additional Payer(s)
        "21", # Processed as Tertiary, Forwarded to Additional Payer(s)
        "22"  # Reversal of Previous Payment
      ].freeze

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
      private_class_method :new

      def initialize(claims)
        # Counted once, over determinable claims only: an unreadable copy is
        # refused for what is wrong with it and makes no key ambiguous.
        key_counts = claims.select { |clm| claim_determinable?(clm) }.map { |clm| claim_key(clm) }.tally
        own_refusals = claims.map { |clm| refusal_for(clm, key_counts) }
        held = held_identifiers(claims, own_refusals)
        entries = []
        unbalanced = []
        claims.zip(own_refusals) do |clm, refusal|
          # A claim with no refusal of its own is determinable, so its
          # identifier is a present String.
          refusal ||= refuse(clm, :related_claim_refused) if held.key?(clm.claim_identifier)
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

      # Identifiers of claims refused for their own reason, as Hash keys for
      # exact String lookup. An identifier that is not a present, validly
      # encoded String relates no claims.
      def held_identifiers(claims, own_refusals)
        claims.zip(own_refusals).each_with_object({}) do |(clm, refusal), held|
          held[clm.claim_identifier] = true if refusal && present_string?(clm.claim_identifier)
        end
      end

      # A frozen copy of a caller's String, so later mutation of the original
      # cannot change the plan; any other value is kept as it is.
      def frozen_copy(value)
        value.is_a?(String) ? value.dup.freeze : value
      end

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

      # valid_encoding? comes first: match? raises on invalid bytes.
      def readable_string?(value)
        value.instance_of?(String) && value.valid_encoding?
      end

      def present_string?(value)
        readable_string?(value) && value.match?(/\S/)
      end

      def array_of?(value, klass)
        value.instance_of?(Array) && value.all? { |item| item.instance_of?(klass) }
      end

      def adjustments_readable?(adjustments)
        array_of?(adjustments, Adjustment) && adjustments.all? { |adj| present_string?(adj.reason_code) }
      end

      def claim_key(clm)
        [ clm.claim_identifier, clm.payer_control_number ]
      end

      def claim_determinable?(clm)
        present_string?(clm.claim_identifier) &&
          present_string?(clm.payer_control_number) &&
          readable_string?(clm.status_code) && clm.status_code.match?(STATUS_FORMAT) &&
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
      def refusal_for(clm, key_counts)
        return refuse(clm, :claim_not_determinable) unless claim_determinable?(clm)
        return refuse(clm, :claim_not_unique) if key_counts.fetch(claim_key(clm)) > 1
        return refuse(clm, :claim_status_not_postable) unless POSTABLE_STATUSES.include?(clm.status_code)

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
          claim_identifier: frozen_copy(clm.claim_identifier),
          payer_control_number: frozen_copy(clm.payer_control_number),
          reason: reason, difference: difference
        )
      end

      def entries_for(clm)
        reversal = reversal?(clm)
        identifier = frozen_copy(clm.claim_identifier)
        control = frozen_copy(clm.payer_control_number)
        build = lambda do |kind, amount, adj = nil, line = nil|
          PostingEntry.new(
            claim_identifier: identifier, payer_control_number: control,
            kind: reversal ? :reversal : kind, amount: amount,
            group_code: frozen_copy(adj&.group_code), reason_code: frozen_copy(adj&.reason_code), service_line: line
          )
        end
        adjustment_entry = lambda do |adj, line = nil|
          build.call(GROUP_KINDS.fetch(adj.group_code, :unclassified), adj.amount, adj, line)
        end

        list = [ build.call(:payer_payment, clm.paid_amount) ]
        clm.adjustments.each { |adj| list << adjustment_entry.call(adj) }
        clm.services.each do |svc|
          line = ServiceLine.new(procedure_code: frozen_copy(svc.procedure_code), serviced_date: svc.serviced_date)
          svc.adjustments.each { |adj| list << adjustment_entry.call(adj, line) }
        end
        list
      end
    end
  end
end
