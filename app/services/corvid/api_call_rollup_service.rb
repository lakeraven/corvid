# frozen_string_literal: true

module Corvid
  # Monthly rollups of corvid_api_call_logs (#61): total calls per tenant,
  # api and endpoint for one calendar month, plus a period row recording
  # that the month was rolled up, how many source rows it counted, whether
  # the month had settled when it ran, and the time zone it was bounded in.
  #
  # - Fails closed: a month with no source rows writes nothing and is
  #   reported as not rolled up, never as zero calls. Zero is only reported
  #   for an api with no calls inside a month that does have a period row.
  # - Never decreases: every run recounts the month from the log and sets
  #   each total to the recount (it never adds). A recount that is lower
  #   than a stored total, or that is missing a stored key, raises
  #   CountDecreased before anything is written.
  # - Settle period: a month is complete only once SETTLE_PERIOD has passed
  #   after it ends, judged against the earlier of the caller's now and the
  #   current time, so a future now cannot mark an open month complete.
  #   A row recorded with a called_at in a month that is already complete
  #   is counted only when that month is re-run.
  # - Completeness never regresses: once a period is complete it stays
  #   complete, and rolled_up_at never moves backwards.
  # - Time zone: months are bounded in Time.zone, and the zone is recorded
  #   on the tenant's first period. A run in any other zone raises
  #   ZoneMismatch and writes nothing; months are never silently
  #   re-bucketed.
  # - No deletion: the log rows are only read. Retention and archival of
  #   corvid_api_call_logs are undecided policy, left for a later slice
  #   of #61.
  #
  # Runs under the given tenant (restoring the caller's context afterwards)
  # in one transaction that first takes a transaction-scoped advisory lock
  # on the tenant-month, so concurrent roll-ups of the same month serialise.
  class ApiCallRollupService
    class CountDecreased < StandardError; end
    class ZoneMismatch < StandardError; end

    LOCK_KEY_PREFIX = "corvid.api_call_rollup"
    SETTLE_PERIOD = 1.day

    Result = Data.define(:status, :complete, :source_calls)

    class << self
      def roll_up!(tenant:, year:, month:, now: Time.current)
        y, m = parse_period(year, month)
        tenant = require_tenant(tenant)
        window = month_window(y, m)
        raise ArgumentError, "#{y}-#{m} starts after now" if window.begin > now

        effective_now = [ now, Time.current ].min
        complete = effective_now >= window.end + SETTLE_PERIOD
        zone = Time.zone.tzinfo.identifier

        TenantContext.with_tenant(tenant) do
          ApiCallRollup.transaction do
            lock_period!(tenant, y, m)
            refuse_zone_mismatch!(tenant, zone)
            write_period(y, m, window, complete, effective_now, zone)
          end
        end
      end

      def monthly(tenant:, year:, month:, api: nil)
        y, m = parse_period(year, month)
        tenant = require_tenant(tenant)
        if !api.nil? && !ApiCallLog::API_NAMES.include?(api.to_s)
          raise ArgumentError, "unknown api #{api.inspect}"
        end

        TenantContext.with_tenant(tenant) do
          period = ApiCallRollupPeriod.find_by(year: y, month: m)
          next { status: :not_rolled_up, total_calls: nil, calls_by_endpoint: nil } unless period

          rollups = ApiCallRollup.where(year: y, month: m)
          rollups = rollups.where(api_name: api.to_s) unless api.nil?
          calls_by_endpoint = rollups.group(:endpoint).sum(:total_calls)
          {
            status: period.complete ? :complete : :partial,
            total_calls: calls_by_endpoint.values.sum,
            calls_by_endpoint: calls_by_endpoint
          }
        end
      end

      private

      def parse_period(year, month)
        y = parse_decimal(year, "year")
        m = parse_decimal(month, "month")
        raise ArgumentError, "month must be 1..12, got #{m}" unless (1..12).cover?(m)

        [ y, m ]
      end

      # Integer() accepts underscores and surrounding whitespace even in base 10.
      def parse_decimal(value, name)
        s = value.to_s
        raise ArgumentError, "#{name} must be a decimal integer, got #{value.inspect}" unless s.match?(/\A\d+\z/)

        Integer(s, 10)
      end

      def require_tenant(tenant)
        raise ArgumentError, "tenant is required" if tenant.to_s.strip.empty?

        tenant.to_s
      end

      def month_window(year, month)
        start = Time.zone.local(year, month, 1)
        start...(start + 1.month)
      end

      def lock_period!(tenant, year, month)
        sql = ActiveRecord::Base.sanitize_sql_array([
          "SELECT pg_advisory_xact_lock(hashtextextended(?, 0))",
          "#{LOCK_KEY_PREFIX}:#{tenant}:#{year}:#{month}"
        ])
        ApiCallRollup.connection.select_value(sql)
      end

      def refuse_zone_mismatch!(tenant, zone)
        stored = ApiCallRollupPeriod.where.not(time_zone: zone).pick(:time_zone)
        return unless stored

        raise ZoneMismatch,
          "#{tenant} periods are bounded in #{stored}; refusing to roll up in #{zone}"
      end

      def write_period(year, month, window, complete, now, zone)
        recount = ApiCallLog.where(called_at: window).group(:api_name, :endpoint).count
        stored = ApiCallRollup.where(year: year, month: month)
        refuse_decrease!(stored, recount)

        if recount.empty? && stored.empty?
          return Result.new(status: :no_source_rows, complete: nil, source_calls: nil)
        end

        recount.each do |(api_name, endpoint), calls|
          rollup = ApiCallRollup.find_or_initialize_by(year: year, month: month, api_name: api_name, endpoint: endpoint)
          rollup.total_calls = calls
          rollup.save!
        end

        source_calls = recount.values.sum
        period = ApiCallRollupPeriod.find_or_initialize_by(year: year, month: month)
        complete ||= period.complete
        rolled_up_at = [ period.rolled_up_at, now ].compact.max
        period.update!(complete: complete, source_calls: source_calls, rolled_up_at: rolled_up_at, time_zone: zone)
        Result.new(status: :rolled_up, complete: complete, source_calls: source_calls)
      end

      def refuse_decrease!(stored, recount)
        stored.each do |rollup|
          key = [ rollup.api_name, rollup.endpoint ]
          counted = recount.fetch(key, 0)
          next if counted >= rollup.total_calls

          raise CountDecreased,
            "#{rollup.year}-#{rollup.month} #{key.join('/')}: recount #{counted} " \
            "is lower than stored #{rollup.total_calls}"
        end
      end
    end
  end
end
