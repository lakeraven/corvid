# frozen_string_literal: true

require "date"

module Corvid
  module Rcm
    # One eligibility answer. `active` true is determined coverage. `active`
    # false is a determined absence of coverage: an explicit inactive status
    # with no counted dates, or with counted dates that exclude the date of
    # service. An inactive status whose counted dates still cover the date of
    # service is `:conflicting_status`, with `active` nil. `active` nil is
    # `:could_not_determine`: the check did not verify coverage, and `reason`
    # says why. Amounts exist only on an active answer. A non-active answer
    # is built with the four top-level amounts nil, `service_type_details`
    # empty, and `benefits` empty, so no caller can attach them.
    #
    # The object never carries a person's name. Member id, plan, and group
    # are the identifiers a 271 is allowed to contribute.
    #
    # Defined as a subclass of Data, not `Data.define(...) { }`. Constants
    # assigned inside that block are defined on `Corvid::Rcm`.
    class EligibilityResponse < Data.define(
      :active,
      :determination,
      :reason,
      :plan_name,
      :group_number,
      :member_identifier,
      :coverage_start,
      :coverage_end,
      :insurance_types,
      :copay,
      :deductible,
      :coinsurance,
      :oop_max,
      :benefits,
      :service_type_details,
      :other_payers
    )
      DETERMINED = :determined
      COULD_NOT_DETERMINE = :could_not_determine

      # Reasons a check can fail to determine coverage. An unknown reason is
      # refused so a typo cannot masquerade as an answer.
      REASONS = %i[
        payer_timeout
        payer_unavailable
        invalid_member_id
        subscriber_not_found
        request_rejected
        unparseable
        no_response
        pending_investigation
        conflicting_status
        no_status
        no_plan_dates
        date_of_service_outside_plan_dates
        missing_request_data
        ambiguous_subscriber
        no_subscriber
        unrecognized_date
        service_type_not_confirmed
      ].freeze

      def self.undetermined(reason)
        new(active: nil, determination: COULD_NOT_DETERMINE, reason: reason)
      end

      def initialize(active:, determination:, reason: nil, plan_name: nil, group_number: nil,
                     member_identifier: nil, coverage_start: nil, coverage_end: nil,
                     insurance_types: [], copay: nil, deductible: nil, coinsurance: nil,
                     oop_max: nil, benefits: [], service_type_details: {}, other_payers: [])
        validate_consistency!(active, determination, reason)
        unless active == true
          copay = nil
          deductible = nil
          coinsurance = nil
          oop_max = nil
          benefits = []
          service_type_details = {}
        end

        super(
          active: active,
          determination: determination,
          reason: reason,
          plan_name: plan_name,
          group_number: group_number,
          member_identifier: member_identifier,
          coverage_start: copy_date(coverage_start),
          coverage_end: copy_date(coverage_end),
          insurance_types: freeze_value(insurance_types || []),
          copay: copay,
          deductible: deductible,
          coinsurance: coinsurance,
          oop_max: oop_max,
          benefits: freeze_value(benefits || []),
          service_type_details: freeze_value(service_type_details || {}),
          other_payers: freeze_value(other_payers || [])
        )
      end

      def active?
        active == true
      end

      def coordination_of_benefits?
        !other_payers.empty?
      end

      # True only on an active answer that carries both Medicare (MA) and
      # Medicaid (MC). An inactive or undetermined answer is not dual eligible.
      def dual_eligible?
        active? && insurance_types.include?("MA") && insurance_types.include?("MC")
      end

      private

      def validate_consistency!(active, determination, reason)
        case active
        when true, false
          return if determination == DETERMINED && reason.nil?

          raise ArgumentError, "active #{active.inspect} requires determination :determined and no reason"
        when nil
          return if determination == COULD_NOT_DETERMINE && REASONS.include?(reason)

          raise ArgumentError, "active nil requires determination :could_not_determine and a documented reason"
        else
          raise ArgumentError, "active must be true, false, or nil (got #{active.class})"
        end
      end

      def copy_date(value)
        value.is_a?(Date) ? value.dup : value
      end

      def freeze_value(value)
        case value
        when Hash
          value.each_with_object({}) { |(key, inner), copy| copy[key] = freeze_value(inner) }.freeze
        when Array
          value.map { |inner| freeze_value(inner) }.freeze
        else
          value
        end
      end
    end
  end
end
