# frozen_string_literal: true

module Corvid
  # Single source for the committee threshold and the three paths that
  # require committee review (cost at or above the threshold, high medical
  # priority, and an explicit flag). A nil cost is coerced to zero (as on
  # main), so it counts as over threshold only when the threshold is zero
  # or below. The threshold callable is resolved whenever the coerced cost
  # is present, which includes nil.
  class CommitteeEligibilityPolicy
    DEFAULT_THRESHOLD = BigDecimal("50000")
    HIGH_PRIORITY_MINIMUM = 3

    def self.site_threshold(adapter: Corvid.adapter)
      adapter.get_site_params&.dig(:committee_threshold)&.to_d || DEFAULT_THRESHOLD
    end

    def initialize(cost:, priority:, flagged:, threshold:)
      @cost = cost
      @priority = priority
      @flagged = flagged
      @threshold = threshold
    end

    # A nil cost is coerced to zero (as on main), so it counts as over
    # threshold only when the threshold is zero or below. The threshold
    # callable is resolved whenever the coerced cost is present, which
    # includes nil.
    def over_threshold?
      dollars = to_dollars(@cost)
      dollars.present? && dollars >= resolved_threshold
    end

    def high_priority?
      @priority.present? && @priority >= HIGH_PRIORITY_MINIMUM
    end

    def flagged?
      !!@flagged
    end

    def required?
      over_threshold? || high_priority? || flagged?
    end

    private

    def to_dollars(cost)
      # A nil cost is coerced to zero (as on main): NilClass#to_d is 0, so
      # it counts as over threshold only when the threshold is zero or
      # below. The threshold callable is resolved whenever the coerced cost
      # is present, which includes nil.
      cost.respond_to?(:to_d) ? cost.to_d : cost
    end

    def resolved_threshold
      @threshold.respond_to?(:call) ? @threshold.call : @threshold
    end
  end
end
