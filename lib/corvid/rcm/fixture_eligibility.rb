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
    #   - a table document that is not a mapping, or whose `members` is not a
    #     mapping → undetermined (no member is on file)
    #   - no member identifier, or one not on file (exact match) → undetermined
    #   - any AAA error → undetermined, with the errors and no plans
    #   - any unreadable plan → undetermined, no plans. A plan is unreadable
    #     when its payer_identifier is blank or not a String, its coverage_end
    #     is absent, nil or blank, or its start and end are both dates with the
    #     start after the end (a one-day window, start == end, is readable).
    #     Only a 9999-year end date means open-ended.
    #
    # Otherwise every readable plan is returned, but only a plan whose
    # payer_identifier equals the inquiry's exactly COUNTS toward the answer,
    # and only a service date that is a plain `Date` (not a DateTime or Time)
    # is a date at all:
    #   - coverage exactly "active", a service date, and a counting plan
    #     covers it → active
    #   - coverage exactly "inactive", a service date, at least one counting
    #     plan, every counting plan has a known start and a known end (an
    #     unknown start is an unknown window; an open-ended plan has not
    #     ended), and the service date is strictly after the latest counting
    #     plan's end → inactive. A date before a plan's start or between plans
    #     is not a no.
    #   - anything else → undetermined
    #
    # Nothing in a response aliases the loaded table: the document is deep
    # frozen on load, and every String is frozen again at the boundary so an
    # injected, unfrozen table yields frozen strings too.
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

        outcome = eligibility_outcome(entry["coverage"], counting_plans(plans, inquiry.payer_identifier),
                                      inquiry.service_date)
        eligibility_response(outcome, entry, plans: plans)
      end

      private

      # The table file as loaded, before any shape is assumed.
      def eligibility_document
        unless defined?(@eligibility_document)
          @eligibility_document = fixture_deep_freeze(YAML.safe_load_file(ELIGIBILITY_TABLE))
        end
        @eligibility_document
      end

      # A frozen copy of a loaded YAML value, all the way down.
      def fixture_deep_freeze(value)
        case value
        when Hash then value.to_h { |key, item| [ fixture_deep_freeze(key), fixture_deep_freeze(item) ] }.freeze
        when Array then value.map { |item| fixture_deep_freeze(item) }.freeze
        when String then value.dup.freeze
        else value.freeze
        end
      end

      # The `members` mapping, or {} when the document has no such mapping, so
      # a malformed table answers undetermined for every member.
      def eligibility_table
        @eligibility_table ||= begin
          document = eligibility_document
          members = document.is_a?(Hash) ? document["members"] : nil
          members.is_a?(Hash) ? members : {}
        end
      end

      # Exact String match only: no strip, no case fold, no prefix.
      def eligibility_entry(member_identifier)
        return nil unless member_identifier.is_a?(String)

        eligibility_table.fetch(member_identifier, nil)
      end

      # Only the payer asked about decides. Exact String match.
      def counting_plans(plans, payer_identifier)
        return [] unless payer_identifier.is_a?(String)

        plans.select { |plan| plan.payer_identifier == payer_identifier }
      end

      # `plans` are the counting plans only.
      def eligibility_outcome(coverage, plans, service_date)
        return :undetermined unless service_date.instance_of?(Date) && plans.any?
        return :active if coverage == "active" && covers?(plans, service_date)
        return :inactive if coverage == "inactive" && ended_before?(plans, service_date)

        :undetermined
      end

      # Every plan has a known window, and the date is after the last one
      # ends. Windows are never inverted (that plan is unreadable), so such a
      # date is covered by none of them.
      def ended_before?(plans, service_date)
        return false unless plans.all? { |plan| plan.coverage_start && plan.coverage_end }

        service_date > plans.map(&:coverage_end).max
      end

      def covers?(plans, service_date)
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
                               description: fixture_text(error["description"]),
                               followup_action: fixture_text(error["followup_action"]))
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

        start = EligibilityDates.parse(plan["coverage_start"])
        finish = fixture_coverage_end(plan.fetch("coverage_end"))
        raise ArgumentError, "coverage_start is after coverage_end" if start && finish && start > finish

        EligibilityPlan.new(
          payer_identifier: fixture_payer(plan.fetch("payer_identifier")),
          plan_name: fixture_text(plan["plan_name"]),
          group_number: fixture_text(plan["group_number"]),
          coverage_start: start,
          coverage_end: finish,
          benefits: benefits.map { |benefit| eligibility_benefit(benefit) }
        )
      end

      def eligibility_benefit(benefit)
        raise TypeError, "benefit must be a mapping" unless benefit.is_a?(Hash)

        EligibilityBenefit.new(
          service_type_code: fixture_text(benefit["service_type_code"]),
          code: fixture_text(benefit["code"]),
          coverage_level: fixture_text(benefit["coverage_level"]),
          amount: fixture_decimal(benefit["amount"], "amount"),
          percent: fixture_decimal(benefit["percent"], "percent"),
          in_network: fixture_flag(benefit["in_network"])
        )
      end

      def fixture_payer(value)
        payer = fixture_string(value, "payer_identifier")
        raise ArgumentError, "payer_identifier must not be blank" if payer.strip.empty?

        payer
      end

      # A missing or blank end date is unreadable, never open-ended: only a
      # present 9999-year date parses to nil.
      def fixture_coverage_end(value)
        raise ArgumentError, "coverage_end must be present" if value.nil? || (value.is_a?(String) && value.strip.empty?)

        EligibilityDates.parse(value)
      end

      # A frozen copy, never the table's own String.
      def fixture_string(value, field)
        return value.dup.freeze if value.is_a?(String)

        raise TypeError, "#{field} must be a String"
      end

      # Pass-through fields: Strings frozen, anything else as given.
      def fixture_text(value)
        value.is_a?(String) ? value.dup.freeze : value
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
          raw_reference: entry.is_a?(Hash) ? fixture_text(entry["raw_reference"]) : nil
        )
      end
    end
  end
end
