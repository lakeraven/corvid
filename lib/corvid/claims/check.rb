# frozen_string_literal: true

require "corvid/claims/check_result"
require "corvid/claims/checks/pricing"

module Corvid
  module Claims
    # Registry of replay checks. Defaults to Pricing; reset! restores that set.
    module Check
      class << self
        def register(check)
          name = check.name
          raise ArgumentError, "check name is blank" if name.nil? || name.to_s.strip.empty?

          registered
          if @checks.any? { |registered_check| registered_check.name.to_s == name.to_s }
            raise ArgumentError, "check name already registered"
          end

          @checks << check
          check
        end

        def registered
          @checks ||= default_checks
        end

        def reset!
          @checks = default_checks
        end

        private

        def default_checks
          [ Checks::Pricing.new ]
        end
      end
    end
  end
end
