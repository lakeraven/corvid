# frozen_string_literal: true

module Corvid
  # The single entry point for PrcReferral state transitions. Guards stay
  # on the AASM machine for this slice (issue #225 later slices move audit
  # and side effects here).
  class ReferralWorkflow
    EVENTS = Corvid::PrcReferral.aasm.events.map(&:name).freeze

    # Statuses whose successful transition emits a patient notification
    # (corvid#916).
    NOTIFIED_STATUSES = %w[submitted authorized denied].freeze

    attr_reader :referral

    def initialize(referral)
      raise ArgumentError, "referral must be a Corvid::PrcReferral" unless referral.is_a?(Corvid::PrcReferral)

      @referral = referral
    end

    def fire!(event)
      name = event_name!(event)
      result = @referral.public_send("#{name}!")
      notify_patient if result && NOTIFIED_STATUSES.include?(@referral.status.to_s)
      result
    end

    def can_fire?(event)
      name = event_name!(event)
      @referral.public_send("may_#{name}?")
    end

    private

    # Runs in its own savepoint, so a failure rolls back only the
    # notification and cannot poison an enclosing transaction. A failure is
    # logged by error class only (never the message, which may carry
    # referral data) and swallowed: the status change stands. If an
    # enclosing transaction later rolls back, the record goes with it.
    #
    # A :could_not_determine outcome (for example a committee denial that
    # recorded no denied determination) emits nothing; it is logged with
    # the status name only, so the gap is visible without leaking data.
    def notify_patient
      result = Corvid::PatientNotification.transaction(requires_new: true) do
        Corvid::ReferralNotificationService.new.notify_status_change(@referral)
      end
      log_not_emitted(result) if result.respond_to?(:outcome) && result.outcome == :could_not_determine
      result
    rescue StandardError => error
      Rails.logger.warn(
        "ReferralWorkflow: patient notification failed error_class=#{error.class.name}"
      )
    end

    def log_not_emitted(result)
      Rails.logger.warn(
        "ReferralWorkflow: patient notification not emitted " \
        "outcome=#{result.outcome} status=#{@referral.status}"
      )
    end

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
