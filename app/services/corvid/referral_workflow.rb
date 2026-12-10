# frozen_string_literal: true

module Corvid
  # The single entry point for PrcReferral state transitions. Guards stay
  # on the AASM machine for this slice (issue #225 later slices move audit
  # and side effects here).
  class ReferralWorkflow
    EVENTS = Corvid::PrcReferral.aasm.events.map(&:name).freeze

    attr_reader :referral

    def initialize(referral)
      raise ArgumentError, "referral must be a Corvid::PrcReferral" unless referral.is_a?(Corvid::PrcReferral)

      @referral = referral
    end

    def fire!(event)
      name = event_name!(event)
      @referral.public_send("#{name}!")
    end

    def can_fire?(event)
      name = event_name!(event)
      @referral.public_send("may_#{name}?")
    end

    private

    def event_name!(event)
      name = event.to_sym if event.is_a?(Symbol) || event.is_a?(String)
      raise ArgumentError, "unknown referral event: #{event.inspect}" unless name && EVENTS.include?(name)

      name
    end
  end
end
