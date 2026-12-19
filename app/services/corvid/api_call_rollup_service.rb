# frozen_string_literal: true

module Corvid
  # Monthly rollups of corvid_api_call_logs (#61): total calls per tenant,
  # api and endpoint for one calendar month, plus a period row recording
  # that the month was rolled up, how many source rows it counted, and
  # whether the month had ended when it ran.
  #
  # - Fails closed: a month with no source rows writes nothing and is
  #   reported as not rolled up, never as zero calls. Zero is only reported
  #   for an api with no calls inside a month that does have a period row.
  # - Never decreases: every run recounts the month from the log and sets
  #   each total to the recount (it never adds). A recount that is lower
  #   than a stored total, or that is missing a stored key, raises
  #   CountDecreased before anything is written.
  # - Partial months: a run before the month ends writes complete: false;
  #   a later run after the month ends recounts and flips it to true.
  # - No deletion: the log rows are only read. Retention and archival of
  #   corvid_api_call_logs are undecided policy, left for a later slice
  #   of #61.
  #
  # Runs under the given tenant (restoring the caller's context afterwards)
  # in one transaction that first takes a transaction-scoped advisory lock
  # on the tenant-month, so concurrent roll-ups of the same month serialise.
  class ApiCallRollupService
    class CountDecreased < StandardError; end

    LOCK_KEY_PREFIX = "corvid.api_call_rollup"

    Result = Data.define(:status, :complete, :source_calls)

    class << self
      def roll_up!(tenant:, year:, month:, now: Time.current)
        y, m = parse_period(year, month)
        tenant = require_tenant(tenant)
        window = month_window(y, m)
        raise ArgumentError, "#{y}-#{m} starts after now" if window.begin > now

        complete = now >= window.end

        TenantContext.with_tenant(tenant) do
          ApiCallRollup.transaction do
            lock_period!(tenant, y, m)
            write_period(y, m, window, complete, now)
          end
        end
      end

      def monthly(tenant:, year:, month:, api: nil)
        y, m = parse_period(year, month)
        tenant = require_tenant(tenant)

        TenantContext.with_tenant(tenant) do
          period = ApiCallRollupPeriod.find_by(year: y, month: m)
          next { status: :not_rolled_up, total_calls: nil, calls_by_endpoint: nil } unless period

          rollups = ApiCallRollup.where(year: y, month: m)
          rollups = rollups.where(api_name: api) if api
          {
            status: period.complete ? :complete : :partial,
            total_calls: rollups.sum(:total_calls),
            calls_by_endpoint: rollups.group(:endpoint).sum(:total_calls)
          }
        end
      end

      private

      def parse_period(year, month)
        y = Integer(year.to_s)
        m = Integer(month.to_s)
        raise ArgumentError, "month must be 1..12, got #{m}" unless (1..12).cover?(m)

        [ y, m ]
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

      def write_period(year, month, window, complete, now)
        recount = ApiCallLog.where(called_at: window).group(:api_name, :endpoint).count
        stored = ApiCallRollup.where(year: year, month: month)
        refuse_decrease!(stored, recount)

        if recount.empty? && stored.empty?
          return Result.new(status: :no_source_rows, complete: complete, source_calls: 0)
        end

        recount.each do |(api_name, endpoint), calls|
          rollup = ApiCallRollup.find_or_initialize_by(year: year, month: month, api_name: api_name, endpoint: endpoint)
          rollup.total_calls = calls
          rollup.save!
        end

        source_calls = recount.values.sum
        period = ApiCallRollupPeriod.find_or_initialize_by(year: year, month: month)
        period.update!(complete: complete, source_calls: source_calls, rolled_up_at: now)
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
