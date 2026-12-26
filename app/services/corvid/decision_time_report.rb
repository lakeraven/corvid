# frozen_string_literal: true

module Corvid
  # Read-only fiscal-year and overdue listings of PRC referral decision times.
  class DecisionTimeReport
    include ExplicitTenantScope

    COUNT_STATUSES = %i[
      cancelled decision_time_not_recorded decision_time_not_configured pending
      decision_overdue decided_on_time decided_late
    ].freeze
    UNDETERMINED = %i[
      clock_not_started facility_time_zone_not_configured decision_time_not_configured
    ].freeze
    DECIDED = DecisionClock::DECIDED_STATUSES

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil)
      assign_explicit_scope!(tenant: tenant, facility: facility)
    end

    def by_fiscal_year(fiscal_year, on: nil)
      guard_ambient_tenant!
      with_service_tenant { fiscal_year_report(fiscal_year, on) }
    end

    def overdue(on: nil)
      guard_ambient_tenant!
      with_service_tenant { overdue_report(on) }
    end

    private

    def clock
      @clock ||= DecisionClock.new(tenant: tenant, facility: facility)
    end

    def scoped_referrals
      scope = PrcReferral.all
      scope = scope.where(facility_identifier: facility) if facility
      scope.to_a
    end

    def fiscal_year_report(fiscal_year, on)
      counts = COUNT_STATUSES.index_with { 0 }
      entries = []
      unknown = []
      not_started = 0
      scoped_referrals.each do |referral|
        if referral.submitted_at.nil?
          not_started += 1 unless %w[draft cancelled].include?(referral.status.to_s)
        elsif zone_name(referral).blank?
          unknown << referral.referral_identifier
        elsif in_fiscal_year?(referral, fiscal_year)
          record_entry(referral, on, counts, entries)
        end
      end
      { fiscal_year: fiscal_year, counts: counts, entries: entries,
        clock_not_started: not_started, time_zone_unknown: unknown }
    end

    def record_entry(referral, on, counts, entries)
      result = clock.check(referral, on: on)
      return unless COUNT_STATUSES.include?(result.status)

      counts[result.status] += 1
      entries << { referral_identifier: referral.referral_identifier,
                   status: result.status, elapsed_days: result.elapsed_days }
    end

    def in_fiscal_year?(referral, fiscal_year)
      zone = TZInfo::Timezone.get(zone_name(referral))
      submitted_on = zone.to_local(referral.submitted_at.utc).to_date
      submitted_on.between?(Date.new(fiscal_year - 1, 10, 1), Date.new(fiscal_year, 9, 30))
    end

    def overdue_report(on)
      overdue_rows = []
      undetermined_rows = []
      scoped_referrals.each do |referral|
        next if %w[draft cancelled].include?(referral.status.to_s)

        result = clock.check(referral, on: on)
        next if decided_as_of?(referral, on)

        if result.status == :decision_overdue
          overdue_rows << { referral_identifier: referral.referral_identifier,
                            elapsed_days: result.elapsed_days, overdue_by_days: result.overdue_by_days }
        elsif UNDETERMINED.include?(result.status)
          undetermined_rows << { referral_identifier: referral.referral_identifier, status: result.status }
        end
      end
      { overdue: overdue_rows, undetermined: undetermined_rows }
    end

    # A currently decided referral is omitted unless its decision is after
    # `on`. A decided status with no decided_at, or with no facility zone,
    # cannot be placed on the timeline, so it is omitted.
    def decided_as_of?(referral, on)
      return false unless DECIDED.include?(referral.status.to_s)
      return true if referral.decided_at.nil?

      name = zone_name(referral)
      return true if name.blank?

      zone = TZInfo::Timezone.get(name)
      on_date = on || zone.to_local(Time.current.utc).to_date
      zone.to_local(referral.decided_at.utc).to_date <= on_date
    end

    def zone_name(referral)
      zones = Corvid.configuration.facility_time_zones[tenant.to_s]
      zones && zones[facility || referral.facility_identifier]
    end
  end
end
