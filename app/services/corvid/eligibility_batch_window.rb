# frozen_string_literal: true

require "zlib"

module Corvid
  # Places scheduled eligibility work off local day 1 in a configured
  # time zone. The first of the month is when coverage churns and every
  # clearinghouse checks at once, so a slot never lands on that day.
  #
  # Monthly reverification opens on local day 2 at the configured hour
  # and spreads payers across the window by a CRC32 of the payer id.
  # A submission asked for on local day 1 is deferred to day 2 inside
  # the off-peak stagger. Any other instant is returned unchanged, in
  # the configured zone.
  #
  # The monthly span ends by local day 4 00:00, and the off-peak stagger
  # is at most 24 hours. Each window is the local wall-clock interval
  # from day 2 at the start hour through the local time that many hours
  # later. Slots divide the minutes that actually elapse between those
  # two instants, so a DST change inside the window cannot place a
  # result outside it. This is the schedule only. The batch endpoint is
  # a follow-up on #407.
  class EligibilityBatchWindow
    def initialize(
      time_zone:,
      monthly_window_start_hour: 18,
      monthly_window_hours: 30,
      slot_minutes: 30,
      off_peak_stagger_hours: 6
    )
      @time_zone = resolve_time_zone(time_zone)
      @monthly_window_start_hour = require_hour(monthly_window_start_hour)
      @monthly_window_hours = require_positive_integer(monthly_window_hours, "monthly_window_hours")
      @slot_minutes = require_positive_integer(slot_minutes, "slot_minutes")
      @off_peak_stagger_hours = require_positive_integer(off_peak_stagger_hours, "off_peak_stagger_hours")
      require_span_bounds
      require_slot_divides_spans
    end

    def peak_day?(at)
      require_requested_at(at).in_time_zone(@time_zone).day == 1
    end

    def monthly_reverification_at(month:, payer_id:)
      month = require_month(month)
      slot_time(
        month.year,
        month.month,
        @monthly_window_start_hour,
        require_payer_id(payer_id),
        @monthly_window_hours
      )
    end

    def submission_at(requested_at:, payer_id:)
      local = require_requested_at(requested_at).in_time_zone(@time_zone)
      payer_id = require_payer_id(payer_id)
      return local unless peak_day?(local)

      slot_time(local.year, local.month, 0, payer_id, @off_peak_stagger_hours)
    end

    private

    def slot_time(year, month, start_hour, payer_id, span_hours)
      window_start, window_end = wall_clock_bounds(year, month, start_hour, span_hours)
      slot = Zlib.crc32(payer_id) % slot_count(window_start, window_end)
      scheduled = window_start + (slot * @slot_minutes).minutes
      refuse_local_day_one(scheduled)
    end

    # Local wall-clock bounds. end_hours is the start hour plus the span,
    # so the end is day 2 advanced by whole days, at the remaining hour.
    def wall_clock_bounds(year, month, start_hour, span_hours)
      window_start = @time_zone.local(year, month, 2, start_hour)
      end_hours = start_hour + span_hours
      window_end = @time_zone.local(year, month, 2 + (end_hours / 24), end_hours % 24)
      [ window_start, window_end ]
    end

    # A correct window starts on day 2. Refuse a day-1 result rather than
    # return it.
    def refuse_local_day_one(at)
      raise ArgumentError, "scheduled time landed on local day 1" if at.day == 1

      at
    end

    def slot_count(window_start, window_end)
      elapsed_minutes = ((window_end - window_start) / 60).floor
      [ elapsed_minutes / @slot_minutes, 1 ].max
    end

    def resolve_time_zone(time_zone)
      unless time_zone.is_a?(String) || time_zone.is_a?(ActiveSupport::TimeZone)
        raise ArgumentError, "time_zone is missing or unknown"
      end

      zone = ActiveSupport::TimeZone[time_zone]
      raise ArgumentError, "time_zone is missing or unknown" if zone.nil?

      zone
    end

    def require_hour(value)
      return value if value.is_a?(Integer) && value.between?(0, 23)

      raise ArgumentError, "monthly_window_start_hour must be an integer from 0 to 23"
    end

    def require_positive_integer(value, name)
      return value if value.is_a?(Integer) && value.positive?

      raise ArgumentError, "#{name} must be a positive integer"
    end

    # Day 2 00:00 plus 48 hours is local day 4 00:00. The off-peak stagger
    # stays on local day 2.
    def require_span_bounds
      if @monthly_window_start_hour + @monthly_window_hours > 48
        raise ArgumentError, "monthly window must end by local day 4 00:00"
      end

      return if @off_peak_stagger_hours <= 24

      raise ArgumentError, "off_peak_stagger_hours must be at most 24"
    end

    def require_slot_divides_spans
      [ @monthly_window_hours, @off_peak_stagger_hours ].each do |hours|
        span_minutes = hours * 60
        next if (span_minutes % @slot_minutes).zero?

        raise ArgumentError, "slot_minutes must divide the #{span_minutes}-minute span"
      end
    end

    # DateTime is a Date subclass, so only an exact Date is a month.
    def require_month(month)
      raise ArgumentError, "month must be a Date" unless month.instance_of?(Date)

      month
    end

    # TimeWithZone reports itself as a Time. Date, DateTime, and String do not.
    def require_requested_at(requested_at)
      return requested_at if requested_at.is_a?(Time)

      raise ArgumentError, "requested_at must be a Time or ActiveSupport::TimeWithZone"
    end

    def require_payer_id(payer_id)
      raise ArgumentError, "payer_id must be a String" unless payer_id.is_a?(String)

      stripped = payer_id.strip
      raise ArgumentError, "payer_id is blank" if stripped.empty?

      stripped
    end
  end
end
