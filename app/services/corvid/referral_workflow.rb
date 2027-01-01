# frozen_string_literal: true

module Corvid
  # The single entry point for PrcReferral state transitions. Guards stay
  # on the AASM machine for this slice (issue #225 later slices move audit
  # and side effects here).
  #
  # fire! and can_fire? both raise ArgumentError when the event is invalid:
  # not a Symbol or String, or not one of the PrcReferral events (EVENTS).
  #
  # fire! raises AASM::InvalidTransition when a known event is refused. A
  # refusal does not by itself mean the system determined no: a refusal
  # can also follow an alternate-resource re-verification that fails or
  # cannot be read. fire! returns false when the record fails to save;
  # writes that callbacks made before the save are kept.
  #
  # can_fire? evaluates guards only and never runs callbacks, so it never
  # re-verifies stale alternate-resource checks. false means refused, or not
  # decidable until fire! re-verifies; true does not promise fire! succeeds.
  #
  # Guards and callbacks can raise other errors through either method.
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
