# frozen_string_literal: true

module Corvid
  # The single entry point for PrcReferral state transitions. Guards stay
  # on the AASM machine for this slice (issue #225 later slices move audit
  # and side effects here).
  #
  # fire! and can_fire? both raise ArgumentError when the event is invalid:
  # not a Symbol or String, or not one of the PrcReferral events (EVENTS).
  #
  # For a known event, fire! raises AASM::InvalidTransition when the event
  # is refused in the current state or its guard fails. can_fire? returns
  # true or false instead; false means the event is refused now.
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
      unless event.is_a?(Symbol) || event.is_a?(String)
        raise ArgumentError, "referral event must be a Symbol or String, got #{event.class}"
      end

      name = event.to_sym
      raise ArgumentError, "unknown referral event: #{name}" unless EVENTS.include?(name)

      name
    end
  end
end
