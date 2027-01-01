# frozen_string_literal: true

module Corvid
  module Claims
    module Checks
      class Pricing
        def name = "pricing"

        def call(context)
          return CheckResult.could_not_determine(context[:allowed_unavailable_reason]) if context[:allowed_cents].nil?
          return CheckResult.could_not_determine(context[:paid_unavailable_reason]) if context[:paid_cents].nil?
          return CheckResult.hold("paid_above_allowed") if context[:paid_cents] > context[:allowed_cents]

          CheckResult.pass
        end
      end
    end
  end
end
