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

  def configure_decision_clock_tenant_only!(tenant:, decision_days: 14, zones: {})
    Corvid.configure do |c|
      c.decision_time_days = { tenant => { "prc" => decision_days } }
      c.facility_time_zones = { tenant => zones }
    end
  end

  def denver_local_time(year, month, day, hour = 12, min = 0, sec = 0)
    TZInfo::Timezone.get("America/Denver").local_time(year, month, day, hour, min, sec)
  end
end