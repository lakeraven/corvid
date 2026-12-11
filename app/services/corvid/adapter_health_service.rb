# frozen_string_literal: true

module Corvid
  # Report only: never decides. No PHI or error text. "unknown" with no
  # finished volume in the window.
  #
  # BillingTransaction has no finish-time column, and updated_at moves on
  # any write. Success evidence uses the request time (created_at): a later
  # write cannot manufacture a recent success. Failure evidence uses
  # updated_at: a late failure is never hidden. Any outstanding pending row
  # blocks "up". A failure later retried to success on the same row is not
  # counted (one row per transaction).
  class AdapterHealthService
    WINDOW_HOURS = 24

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
          connections: connections_for(counts, last_success)
        }
      end

      private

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

      # group(...).count and maximum(created_at) only. Never loads a row or a PHI column.
      def window_aggregates(tenant, now)
        window = (now - WINDOW_HOURS.hours)..now
        TenantContext.with_tenant(tenant) do
          scope = BillingTransaction.where(tenant_identifier: tenant)
          [ window_counts(scope, window, now), last_success_by_type(scope, now) ]
        end
      end

      def window_counts(scope, window, now)
        {
          completed: count_by_type(completed_in_window(scope, window, now)),
          failed: count_by_type(failed_in_window(scope, window)),
          pending: count_by_type(pending_in_window(scope, window)),
          pending_outstanding: count_by_type(pending_outstanding(scope, now))
        }
      end

      # Request time in [now - 24h, now], and the row was not written after now.
      def completed_in_window(scope, window, now)
        scope.where(status: "completed", created_at: window).where(updated_at: ..now)
      end

      # Finish evidence. updated_at in [now - 24h, now] so a late failure stays visible.
      def failed_in_window(scope, window)
        scope.where(status: "failed", updated_at: window)
      end

      def pending_in_window(scope, window)
        scope.where(status: "pending", created_at: window)
      end

      # Any age. created_at <= now. A future pending row is not outstanding.
      def pending_outstanding(scope, now)
        scope.where(status: "pending", created_at: ..now)
      end

      def count_by_type(scope)
        scope.group(:transaction_type).count
      end

      # maximum(created_at) of completed rows with both stamps at or before now.
      def last_success_by_type(scope, now)
        completed_as_of(scope, now).group(:transaction_type).maximum(:created_at)
      end

      def completed_as_of(scope, now)
        scope.where(status: "completed", created_at: ..now, updated_at: ..now)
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
