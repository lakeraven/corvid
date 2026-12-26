# frozen_string_literal: true

# Shared configuration and time helpers for referral decision-clock specs.
module DecisionClockTestHelpers
  DECISION_CLOCK_STATUSES_IN_COUNTS = %i[
    cancelled
    decision_time_not_recorded
    decision_time_not_configured
    pending
    decision_overdue
    decided_on_time
    decided_late
  ].freeze

  def configure_decision_clock!(
    tenant:,
    facility:,
    decision_days: 14,
    zone: "America/Denver",
    extra_zones: {}
  )
    zones = { facility => zone }.merge(extra_zones)
    Corvid.configure do |c|
      c.decision_time_days = { tenant => { "prc" => decision_days } }
      c.facility_time_zones = { tenant => zones }
    end
  end

  def configure_decision_clock_tenant_only!(tenant:, decision_days: nil, zones: {})
    Corvid.configure do |c|
      if decision_days.nil?
        c.decision_time_days = {}
      else
        c.decision_time_days = { tenant => { "prc" => decision_days } }
      end
      c.facility_time_zones = { tenant => zones }
    end
  end

  def denver_local_time(year, month, day, hour = 12, min = 0, sec = 0)
    ActiveSupport::TimeZone["America/Denver"].local(year, month, day, hour, min, sec)
  end

  # Values that must be rejected wherever decision-clock APIs take an explicit calendar day.
  INVALID_CALENDAR_DAY_ARGUMENTS = [
    Time.utc(2001, 4, 15, 12, 0, 0),
    DateTime.new(2001, 4, 15, 12, 0, 0),
    "2001-04-15"
  ].freeze
end
