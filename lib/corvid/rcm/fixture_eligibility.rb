# frozen_string_literal: true

require "bigdecimal"
require "date"
require "yaml"

require_relative "eligibility"

module Corvid
  module Rcm
    # `check_eligibility` for `FixtureClearinghouseClient`: synthetic 271
    # answers keyed by member identifier, read from
    # `data/eligibility_responses.yml`.
    #
    # Fails closed. In order:
    #   - no member identifier, or one not on file (exact match) → undetermined
    #   - any AAA error → undetermined, with the errors and no plans
    #   - any unreadable plan → undetermined, no plans
    #   - coverage exactly "inactive" → inactive
    #   - coverage exactly "active" and some plan's window covers the
    #     service date → active
    #   - anything else → undetermined
    #
    # The including class must provide `@clock`.
    module FixtureEligibility
      ELIGIBILITY_TABLE = File.expand_path("data/eligibility_responses.yml", __dir__)

      # Errors this module's own parsing raises for a malformed entry. Nothing
      # else is rescued.
      UNREADABLE = [ ArgumentError, TypeError, KeyError ].freeze
      private_constant :UNREADABLE

      def check_eligibility(inquiry)
        unless inquiry.is_a?(EligibilityInquiry)
          raise ArgumentError, "check_eligibility takes a Corvid::Rcm::EligibilityInquiry, got #{inquiry.class}"
        end

        entry = eligibility_entry(inquiry.member_identifier)
        return eligibility_response(:undetermined) unless entry.is_a?(Hash)

        errors = eligibility_errors(entry)
        return eligibility_response(:undetermined, entry, errors: errors || []) if errors.nil? || errors.any?

        plans = eligibility_plans(entry)
        return eligibility_response(:undetermined, entry) if plans.nil?

        eligibility_response(eligibility_outcome(entry["coverage"], plans, inquiry.service_date), entry, plans: plans)
      end

      private

      def eligibility_table
        @eligibility_table ||= YAML.safe_load_file(ELIGIBILITY_TABLE).fetch("members").freeze
      end

      # Exact String match only: no strip, no case fold, no prefix.
      def eligibility_entry(member_identifier)
        return nil unless member_identifier.is_a?(String)

        eligibility_table.fetch(member_identifier, nil)
      end

      def eligibility_outcome(coverage, plans, service_date)
        return :inactive if coverage == "inactive"
        return :active if coverage == "active" && plans.any? && covers?(plans, service_date)

        :undetermined
      end

      def covers?(plans, service_date)
        return false unless service_date.is_a?(Date)

        plans.any? do |plan|
          start = plan.coverage_start
          finish = plan.coverage_end
          !start.nil? && start <= service_date && (finish.nil? || service_date <= finish)
        end
      end

      # nil when the AAA list cannot be read: that is still not an answer.
      def eligibility_errors(entry)
        raw = entry.fetch("aaa_errors", [])
        raise TypeError, "aaa_errors must be a list" unless raw.is_a?(Array)

        raw.map do |error|
          raise TypeError, "aaa error must be a mapping" unless error.is_a?(Hash)

          EligibilityError.new(code: fixture_string(error.fetch("code"), "aaa code"),
                               description: error["description"], followup_action: error["followup_action"])
        end
      rescue *UNREADABLE
        nil
      end

      # nil when any plan cannot be read.
      def eligibility_plans(entry)
        raw = entry.fetch("plans", [])
        raise TypeError, "plans must be a list" unless raw.is_a?(Array)

        raw.map { |plan| eligibility_plan(plan) }
      rescue *UNREADABLE
        nil
      end

      def eligibility_plan(plan)
        raise TypeError, "plan must be a mapping" unless plan.is_a?(Hash)

        benefits = plan.fetch("benefits", [])
        raise TypeError, "benefits must be a list" unless benefits.is_a?(Array)

        EligibilityPlan.new(
          payer_identifier: fixture_string(plan.fetch("payer_identifier"), "payer_identifier"),
          plan_name: plan["plan_name"],
          group_number: plan["group_number"],
          coverage_start: EligibilityDates.parse(plan["coverage_start"]),
          coverage_end: EligibilityDates.parse(plan["coverage_end"]),
          benefits: benefits.map { |benefit| eligibility_benefit(benefit) }
        )
      end

      def eligibility_benefit(benefit)
        raise TypeError, "benefit must be a mapping" unless benefit.is_a?(Hash)

        EligibilityBenefit.new(
          service_type_code: benefit["service_type_code"],
          code: benefit["code"],
          coverage_level: benefit["coverage_level"],
          amount: fixture_decimal(benefit["amount"], "amount"),
          percent: fixture_decimal(benefit["percent"], "percent"),
          in_network: fixture_flag(benefit["in_network"])
        )
      end

      def fixture_string(value, field)
        return value if value.is_a?(String)

        raise TypeError, "#{field} must be a String"
      end

      # Amounts are quoted strings in the table so they never pass through a
      # Float.
      def fixture_decimal(value, field)
        return nil if value.nil?

        BigDecimal(fixture_string(value, field))
      end

      def fixture_flag(value)
        return value if value.nil? || value == true || value == false

        raise TypeError, "in_network must be true, false or absent"
      end

      def eligibility_response(outcome, entry = nil, plans: [], errors: [])
        EligibilityResponse.new(
          outcome: outcome,
          plans: plans,
          errors: errors,
          as_of: @clock.call,
          raw_reference: entry.is_a?(Hash) ? entry["raw_reference"] : nil
        )
      end
    end
  end
end
