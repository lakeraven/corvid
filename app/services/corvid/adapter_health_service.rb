# frozen_string_literal: true

module Corvid
  # Report only: never decides. No PHI or error text. "unknown" with no
  # finished volume in the window.
  #
  # BillingTransaction has no finish-time column, and updated_at moves on
  # any write. Success evidence uses the request time (created_at): a later
  # write cannot manufacture a recent success. Failure evidence uses
  # updated_at with no upper bound: a future-stamped failure counts, so the
  # report errs toward worse. Any outstanding pending row blocks "up". A
  # failure later retried to success on the same row is not counted (one
  # row per transaction).
  class AdapterHealthService
    WINDOW_HOURS = 24

    COMPLETED_COUNT_SQL = <<~SQL.squish
      COUNT(*) FILTER (
        WHERE status = ? AND created_at >= ? AND created_at <= ? AND updated_at <= ?
      )
    SQL
    FAILED_COUNT_SQL = "COUNT(*) FILTER (WHERE status = ? AND updated_at >= ?)"
    PENDING_COUNT_SQL = "COUNT(*) FILTER (WHERE status = ? AND created_at >= ? AND created_at <= ?)"
    OUTSTANDING_COUNT_SQL = "COUNT(*) FILTER (WHERE status = ? AND created_at <= ?)"
    LAST_SUCCESS_SQL = <<~SQL.squish
      MAX(created_at) FILTER (
        WHERE status = ? AND created_at <= ? AND updated_at <= ?
      )
    SQL

    class << self
      def connection_health(tenant:)
        require_explicit_tenant!(tenant)
        now = Time.current
        counts, last_success = window_aggregates(tenant, now)
        {
          tenant: tenant,
          generated_at: now,
          window_hours: WINDOW_HOURS,
          edi_adapter: EligibilityDashboardService.adapter_status(tenant: tenant),
          connections: connections_for(counts, last_success),
          payer_enrollment: payer_enrollment_for(tenant)
        }
      end

      private

      # Runs only after require_explicit_tenant!. The reader receives that
      # tenant and TenantContext is not read.
      def payer_enrollment_for(tenant)
        PayerEnrollmentHealth.report(
          tenant: tenant,
          reader: Corvid.configuration.payer_enrollment_reader
        )
      end

      # Blank is a missing tenant. Never substitute TenantContext.
      # An ambient mismatch is refused before a query, including a non-String.
      # Any other non-String raises ArgumentError and does not query.
      def require_explicit_tenant!(tenant)
        raise MissingTenantContextError, "tenant is required" if tenant.blank?

        ambient = TenantContext.current_tenant_identifier
        if ambient.present? && ambient != tenant
          raise CrossTenantAccessError, "ambient tenant does not match service tenant"
        end

        raise ArgumentError, "tenant must be a String" unless tenant.is_a?(String)
      end

      def window_aggregates(tenant, now)
        TenantContext.with_tenant(tenant) do
          fold_aggregate_rows(aggregate_rows(tenant, now))
        end
      end

      # One statement so the per-type counts and last success share a snapshot.
      # Times are bound through Arel, never interpolated. pluck does not
      # instantiate a row or select error text or identifier columns.
      def aggregate_rows(tenant, now)
        window_start = now - WINDOW_HOURS.hours
        tenant_relation(tenant).group(:transaction_type).pluck(
          :transaction_type,
          *aggregate_projections(window_start, now)
        )
      end

      # An enclosing scoping block must not filter the counts and the explicit tenant filter remains.
      def tenant_relation(tenant)
        BillingTransaction.unscoped.where(tenant_identifier: tenant)
      end

      def aggregate_projections(window_start, now)
        [
          bound_sql(COMPLETED_COUNT_SQL, "completed", window_start, now, now),
          bound_sql(FAILED_COUNT_SQL, "failed", window_start),
          bound_sql(PENDING_COUNT_SQL, "pending", window_start, now),
          bound_sql(OUTSTANDING_COUNT_SQL, "pending", now),
          bound_sql(LAST_SUCCESS_SQL, "completed", now, now)
        ]
      end

      def bound_sql(statement, *binds)
        Arel.sql(statement, *binds)
      end

      def fold_aggregate_rows(rows)
        counts = empty_counts
        last_success = {}
        rows.each { |row| store_aggregate_row(counts, last_success, row) }
        [ counts, last_success ]
      end

      def empty_counts
        {
          completed: {},
          failed: {},
          pending: {},
          pending_outstanding: {}
        }
      end

      def store_aggregate_row(counts, last_success, row)
        type, completed, failed, pending, outstanding, success_at = row
        counts[:completed][type] = completed.to_i
        counts[:failed][type] = failed.to_i
        counts[:pending][type] = pending.to_i
        counts[:pending_outstanding][type] = outstanding.to_i
        last_success[type] = cast_success_at(success_at)
      end

      def cast_success_at(value)
        value&.in_time_zone
      end

      def connections_for(counts, last_success)
        BillingTransaction::TRANSACTION_TYPES.index_with do |type|
          connection_for(type, counts, last_success)
        end
      end

      def connection_for(type, counts, last_success)
        completed, failed, pending, outstanding = volumes(type, counts)
        {
          transaction_type: type,
          status: connection_status(completed, failed, outstanding),
          last_success_at: last_success[type],
          completed_24h: completed,
          failed_24h: failed,
          pending_24h: pending,
          pending_outstanding: outstanding,
          error_rate_24h: error_rate(completed, failed),
          average_latency_ms: nil,
          latency_available: false
        }
      end

      def volumes(type, counts)
        %i[completed failed pending pending_outstanding].map { |key| counts[key].fetch(type, 0) }
      end

      def connection_status(completed, failed, pending_outstanding)
        return "unknown" if (completed + failed).zero?
        return "down" if completed.zero?
        return "up" if failed.zero? && pending_outstanding.zero?

        "degraded"
      end

      def error_rate(completed, failed)
        finished = completed + failed
        return if finished.zero?

        (failed.to_f / finished).round(4)
      end
    end
  end
end
