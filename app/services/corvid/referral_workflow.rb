# frozen_string_literal: true

module Corvid
  # The single entry point for PrcReferral state transitions. Guards stay
  # on the AASM machine for this slice (issue #225 later slices move audit
  # and side effects here).
  #
  # fire! and can_fire? both raise ArgumentError when the event is invalid:
  # not a Symbol or String, or not one of the PrcReferral events (EVENTS).
  #
  # fire! raises AASM::InvalidTransition when a known event is refused in the
  # current state or its guard fails. It returns false on a failed save
  # (whiny_persistence is false) without rolling back callback writes made
  # before the save, such as the checklist's management approval, or
  # re-verification evidence. Database errors still raise.
  #
  # can_fire? runs guards only, never callbacks, so it never re-verifies stale
  # alternate-resource checks; false means refused or not decidable until fire!
  # re-verifies. A re-verification that fails or cannot be read leaves the check
  # stale, and fire! raises the same InvalidTransition as a determined no; use
  # PrcReferral#authorization_blockers, which reports that check "not current".
  #
  # Only guards refuse (callback results are ignored), but true does not
  # promise fire! succeeds: its guard may see different input (approve_management
  # is offered while pending_approval_by is blank; dual control is enforced at
  # fire time, and firing without it raises ArgumentError when the referral has
  # an eligibility checklist), the save may fail, or a callback may raise.
  # requires_committee? (complete_priority_assignment) calls Corvid.adapter, so
  # both methods can raise adapter errors for that event.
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
