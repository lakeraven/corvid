# frozen_string_literal: true

module Corvid
  # Decides whether an eligibility check runs on the interactive path or
  # in the scheduled batch. The purpose is why the check was asked. The
  # route is :interactive or :scheduled.
  #
  # A String or Symbol purpose is read as its symbol. Any other type,
  # and a blank or unknown purpose, is refused. An unknown purpose is
  # refused without repeating the caller's value.
  #
  # :referral_created also requires gates_active_decision, and that value
  # must be exactly true or false. Nil and every other value are refused:
  # a missing answer is not a decision. The flag is refused for every
  # other purpose.
  #
  # A referral-created check that does not gate an active decision is
  # demoted to the scheduled batch. Sending the batch, sharing response
  # handling, and performing that demotion are follow-ups on #407.
  class EligibilityCheckRoute
    PURPOSES = %i[
      front_desk
      referral_decision
      schedule_sweep
      monthly_reverification
      alternate_resource_refresh
      referral_created
    ].freeze

    FIXED_ROUTES = {
      front_desk: :interactive,
      referral_decision: :interactive,
      schedule_sweep: :scheduled,
      monthly_reverification: :scheduled,
      alternate_resource_refresh: :scheduled
    }.freeze
    private_constant :FIXED_ROUTES

    FIXED_REASONS = {
      front_desk: "Front desk needs an answer while the person is present.",
      referral_decision: "A referral decision is waiting on this eligibility answer.",
      schedule_sweep: "A schedule sweep runs in the scheduled batch.",
      monthly_reverification: "Monthly reverification runs in the scheduled batch.",
      alternate_resource_refresh: "Alternate-resource refresh runs in the scheduled batch."
    }.freeze
    private_constant :FIXED_REASONS

    Classification = Data.define(:route, :purpose, :reason) do
      def interactive?
        route == :interactive
      end

      def scheduled?
        route == :scheduled
      end
    end

    class << self
      def classify(purpose:, gates_active_decision: nil)
        known = known_purpose(purpose)
        route = route_for(known, gates_active_decision)
        Classification.new(route:, purpose: known, reason: reason_for(known, route))
      end

      private

      def known_purpose(purpose)
        unless purpose.is_a?(String) || purpose.is_a?(Symbol)
          raise ArgumentError, "purpose must be a String or Symbol"
        end

        token = purpose.to_s.strip
        raise ArgumentError, "purpose is blank" if token.empty?

        symbol = token.to_sym
        raise ArgumentError, "unknown purpose" unless PURPOSES.include?(symbol)

        symbol
      end

      def route_for(purpose, gates_active_decision)
        return referral_created_route(gates_active_decision) if purpose == :referral_created

        fixed_route(purpose, gates_active_decision)
      end

      def referral_created_route(gates_active_decision)
        return :interactive if true.equal?(gates_active_decision)
        return :scheduled if false.equal?(gates_active_decision)

        raise ArgumentError, "referral_created requires gates_active_decision to be true or false"
      end

      def fixed_route(purpose, gates_active_decision)
        unless nil.equal?(gates_active_decision)
          raise ArgumentError, "gates_active_decision is only valid for referral_created"
        end

        FIXED_ROUTES.fetch(purpose)
      end

      def reason_for(purpose, route)
        return referral_created_reason(route) if purpose == :referral_created

        FIXED_REASONS.fetch(purpose)
      end

      def referral_created_reason(route)
        if route == :interactive
          "Referral creation gates an active decision, so the check stays interactive."
        else
          "Referral creation does not gate an active decision, so the check is demoted to the scheduled batch."
        end
      end
    end
  end
end
