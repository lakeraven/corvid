# frozen_string_literal: true

require "bigdecimal"
require "date"

require_relative "aaa_retry_policy"

module Corvid
  module Rcm
    # Real-time eligibility (X12 270 inquiry / 271 response) as typed values.
    #
    # The rule everything here serves: UNKNOWN IS NEVER NO, AND NEVER YES.
    # A 271 that carries an AAA error, a member the payer cannot find, a plan
    # whose dates cannot be read, or an answer nobody mapped is
    # `:undetermined` — the system could not determine coverage. Only an
    # explicit inactive answer is `:inactive` (determined no), and only a
    # clean active answer whose plan window covers the service date is
    # `:active`.
    #
    # Exception messages name the field at fault and never the value: the
    # values are member and patient identifiers.

    # Reads a 271 date (DTP segment). Two shapes only: `CCYYMMDD` and
    # `CCYY-MM-DD`. A blank date is nil. Anything else, including an impossible
    # calendar date, raises — it is never quietly nil, because a nil end date
    # means "open-ended". A year of 9999 is the payer's placeholder for
    # open-ended coverage and reads as nil, never as a real date.
    module EligibilityDates
      COMPACT = /\A([0-9]{4})([0-9]{2})([0-9]{2})\z/
      DASHED = /\A([0-9]{4})-([0-9]{2})-([0-9]{2})\z/
      PLACEHOLDER_YEAR = 9999

      module_function

      def parse(value)
        return nil if value.nil? || value == ""
        raise ArgumentError, "eligibility date must be a String" unless value.is_a?(String)

        match = COMPACT.match(value) || DASHED.match(value)
        raise ArgumentError, "eligibility date is not CCYYMMDD or CCYY-MM-DD" if match.nil?

        year, month, day = match.captures.map { |part| Integer(part, 10) }
        raise ArgumentError, "eligibility date is not a calendar date" unless Date.valid_date?(year, month, day)
        return nil if year == PLACEHOLDER_YEAR

        Date.new(year, month, day)
      end
    end

    # One 270 inquiry. `patient_identifier` is an opaque token, not a name or
    # MRN; `member_identifier` is the payer's subscriber id when known.
    EligibilityInquiry = Data.define(
      :patient_identifier,
      :payer_identifier,
      :member_identifier,
      :service_date,
      :service_type_codes,
      :provider_npi
    ) do
      def initialize(patient_identifier:, payer_identifier:, service_date:, member_identifier: nil,
                     service_type_codes: [ "30" ], provider_npi: nil)
        require_present(patient_identifier, "patient_identifier")
        require_present(payer_identifier, "payer_identifier")
        raise ArgumentError, "service_type_codes must be an Array" unless service_type_codes.is_a?(Array)

        super(patient_identifier: patient_identifier, payer_identifier: payer_identifier,
              member_identifier: member_identifier, service_date: service_date,
              service_type_codes: service_type_codes.dup.freeze, provider_npi: provider_npi)
      end

      private

      def require_present(value, field)
        return if value.is_a?(String) && !value.strip.empty?

        raise ArgumentError, "#{field} is required"
      end
    end

    # One EB segment. Codes are carried opaquely: this type assigns no meaning
    # to a benefit code. `amount` is a BigDecimal, never a Float.
    EligibilityBenefit = Data.define(
      :service_type_code,
      :code,
      :coverage_level,
      :amount,
      :percent,
      :in_network
    ) do
      def initialize(service_type_code: nil, code: nil, coverage_level: nil, amount: nil, percent: nil,
                     in_network: nil)
        super
      end
    end

    # One AAA segment on a 271. Its presence means the payer did not answer
    # the question; it is never a coverage answer.
    EligibilityError = Data.define(:code, :description, :followup_action) do
      def initialize(code:, description: nil, followup_action: nil)
        super
      end

      # How `AaaRetryPolicy` classifies this code. Unknown codes are
      # `unmapped?`, never retryable and never correctable input.
      def classification
        AaaRetryPolicy.new.classify(code)
      end
    end

    # One plan on a 271. A nil `coverage_end` is open-ended; a nil
    # `coverage_start` covers no date at all. A String `payer_identifier` is
    # stored as a frozen copy so later mutation of the caller's String cannot
    # rewrite the evidence an `:active` response already accepted. Anything
    # else, including nil, is stored as given.
    EligibilityPlan = Data.define(
      :payer_identifier,
      :plan_name,
      :group_number,
      :coverage_start,
      :coverage_end,
      :benefits
    ) do
      def initialize(payer_identifier:, plan_name:, group_number:, coverage_start:, coverage_end:, benefits: [])
        raise ArgumentError, "benefits must be an Array" unless benefits.is_a?(Array)

        stored_payer = payer_identifier.is_a?(String) ? payer_identifier.dup.freeze : payer_identifier
        super(payer_identifier: stored_payer, plan_name: plan_name, group_number: group_number,
              coverage_start: coverage_start, coverage_end: coverage_end, benefits: benefits.dup.freeze)
      end
    end

    # `:active` — determined yes for the service date.
    # `:inactive` — determined no: the payer explicitly said inactive.
    # `:undetermined` — could not determine. Errors, timeouts, unknown
    #   members, unreadable or unmapped answers all land here.
    ELIGIBILITY_OUTCOMES = %i[active inactive undetermined].freeze

    # The 271 answer collapsed to one outcome, with the plans and AAA errors
    # that support it. `as_of` is when the answer was received. `plans` and
    # `errors` are stored as plain Array copies, so a caller's Array subclass
    # cannot hide entries from the check. An `:active` response is refused
    # unless every copied plans entry is an EligibilityPlan, at least one of
    # those plans has a coverage_start that is a Date and a payer_identifier
    # that is a non-blank String, and the copied errors are empty. Absence of
    # a start date or payer is not evidence of active coverage.
    # `:inactive` and `:undetermined` need no plan.
    EligibilityResponse = Data.define(:outcome, :plans, :errors, :as_of, :raw_reference) do
      def initialize(outcome:, plans: [], errors: [], as_of: nil, raw_reference: nil)
        unless ELIGIBILITY_OUTCOMES.include?(outcome)
          raise ArgumentError, "outcome must be one of #{ELIGIBILITY_OUTCOMES.join(', ')}"
        end
        raise ArgumentError, "plans must be an Array" unless plans.is_a?(Array)
        raise ArgumentError, "errors must be an Array" unless errors.is_a?(Array)

        super(outcome: outcome, plans: [ *plans ].freeze, errors: [ *errors ].freeze, as_of: as_of,
              raw_reference: raw_reference)
        refuse_active_without_evidence
      end

      def active?
        outcome == :active
      end

      def inactive?
        outcome == :inactive
      end

      def undetermined?
        outcome == :undetermined
      end

      private

      # Checks the stored copies, so `.new`, `.[]` and `#with` share one rule.
      def refuse_active_without_evidence
        return unless outcome == :active

        unless plans.all?(EligibilityPlan)
          raise ArgumentError, "outcome :active requires every plans entry to be an EligibilityPlan"
        end
        unless plans.any? { |plan| active_plan_evidence?(plan) }
          raise ArgumentError,
                "outcome :active is missing a plan with a coverage_start Date and a non-blank payer_identifier"
        end
        return if errors.empty?

        raise ArgumentError, "outcome :active conflicts with errors"
      end

      # A missing start or payer is not evidence that the plan is active.
      def active_plan_evidence?(plan)
        start = plan.coverage_start
        payer = plan.payer_identifier
        start.is_a?(Date) && payer.is_a?(String) && !payer.strip.empty?
      end
    end
  end
end
