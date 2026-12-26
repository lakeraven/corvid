# frozen_string_literal: true

module Corvid
  # Read-only standing of one PRC referral against the tenant's configured
  # decision time. A missing zone or decision time is reported, never assumed.
  class DecisionClock
    include ExplicitTenantScope

    PROGRAM_CODE = "prc"
    DECIDED_STATUSES = %w[authorized denied deferred].freeze
    LABELS = {
      clock_not_started: "clock not started", cancelled: "cancelled",
      facility_time_zone_not_configured: "facility time zone not configured",
      decision_time_not_recorded: "decision time not recorded",
      decision_time_not_configured: "decision time not configured",
      pending: "decision pending", decision_overdue: "decision overdue",
      decided_on_time: "decided on time", decided_late: "decided late"
    }.freeze
    NO_ELAPSED = %i[
      clock_not_started cancelled facility_time_zone_not_configured decision_time_not_recorded
    ].freeze
    UNDETERMINED = %i[
      clock_not_started facility_time_zone_not_configured
      decision_time_not_configured decision_time_not_recorded
    ].freeze

    Result = Data.define(:status, :label, :elapsed_days, :decision_time_days, :overdue_by_days) do
      def on_time? = status == :decided_on_time
      def late? = status == :decided_late
      def overdue? = status == :decision_overdue
    end

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil)
      assign_explicit_scope!(tenant: tenant, facility: facility)
    end

    def check(referral, on: nil)
      require_on_date!(on)
      guard_referral!(referral)
      with_service_tenant { evaluate(referral, on) }
    end

    private

    def require_on_date!(on)
      return if on.nil? || on.instance_of?(Date)

      raise ArgumentError, "on must be a Date"
    end

    def evaluate(referral, on)
      return result(:clock_not_started) if referral.submitted_at.nil?

      zone = timezone_for(referral)
      return result(:clock_not_started) if zone && submitted_after?(referral, on, zone)
      return result(:cancelled) if referral.status.to_s == "cancelled"
      return result(:facility_time_zone_not_configured) if zone.nil?

      evaluate_in_zone(referral, on, zone)
    end

    def submitted_after?(referral, on, zone)
      on_date = on || local_date(Time.current, zone)
      local_date(referral.submitted_at, zone) > on_date
    end

    def evaluate_in_zone(referral, on, zone)
      on_date = on || local_date(Time.current, zone)
      submitted_on = local_date(referral.submitted_at, zone)
      return result(:clock_not_started) if submitted_on > on_date
      return result(:decision_time_not_recorded) if missing_decision_time?(referral)

      timed_result(referral, on_date, submitted_on, zone)
    end

    def timed_result(referral, on_date, submitted_on, zone)
      decided = decided_as_of?(referral, on_date, zone)
      end_on = decided ? local_date(referral.decided_at, zone) : on_date
      elapsed = (end_on - submitted_on).to_i
      days = configured_days
      status = timed_status(elapsed, days, decided)
      overdue_by = status == :decision_overdue ? elapsed - days : nil
      result(status, elapsed: elapsed, overdue_by: overdue_by)
    end

    def timed_status(elapsed, days, decided)
      return :decision_time_not_configured if days.nil?
      if decided
        elapsed > days ? :decided_late : :decided_on_time
      else
        elapsed > days ? :decision_overdue : :pending
      end
    end

    def missing_decision_time?(referral)
      return false unless DECIDED_STATUSES.include?(referral.status.to_s)
      return true if referral.decided_at.nil?

      referral.submitted_at.present? && referral.decided_at < referral.submitted_at
    end

    def decided_as_of?(referral, on_date, zone)
      return false unless DECIDED_STATUSES.include?(referral.status.to_s) && referral.decided_at

      local_date(referral.decided_at, zone) <= on_date
    end

    def timezone_for(referral)
      name = configured_zone_name(referral)
      TZInfo::Timezone.get(name) if name.present?
    end

    def configured_zone_name(referral)
      zones = Corvid.configuration.facility_time_zones[tenant.to_s]
      zones && zones[facility || referral.facility_identifier]
    end

    def configured_days
      Corvid.configuration.decision_time_days.dig(tenant.to_s, PROGRAM_CODE)
    end

    def local_date(time, zone)
      zone.to_local(time.utc).to_date
    end

    def result(status, elapsed: nil, overdue_by: nil)
      Result.new(
        status: status, label: LABELS.fetch(status),
        elapsed_days: NO_ELAPSED.include?(status) ? nil : elapsed,
        decision_time_days: configured_days, overdue_by_days: overdue_by
      )
    end
  end
end
