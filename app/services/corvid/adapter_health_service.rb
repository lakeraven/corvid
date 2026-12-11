# frozen_string_literal: true

module Corvid
  # Report only: never decides. No PHI or error text. "unknown" with no data.
  # Finished rows (completed or failed) belong to the window by their finish
  # time, updated_at, in [now - 24h, now]. Pending rows belong by created_at
  # in that same window. Pending rows in the window keep a connection from
  # reading "up".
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

      # group.count and maximum(updated_at) only. Never loads a row or a PHI column.
      # Finished rows are counted by updated_at; pending rows by created_at.
      def window_aggregates(tenant, now)
        window = (now - WINDOW_HOURS.hours)..now
        TenantContext.with_tenant(tenant) do
          for_tenant = BillingTransaction.where(tenant_identifier: tenant)
          [ window_counts(for_tenant, window), last_success_by_type(for_tenant, now) ]
        end
      end

      def window_counts(for_tenant, window)
        finished_counts(for_tenant, window).merge(pending_counts(for_tenant, window))
      end

      def finished_counts(for_tenant, window)
        for_tenant.where(status: %w[completed failed], updated_at: window).group(:transaction_type, :status).count
      end

      def pending_counts(for_tenant, window)
        for_tenant.where(status: "pending", created_at: window).group(:transaction_type, :status).count
      end

      # No lower bound: the newest completed finish at or before now.
      def last_success_by_type(for_tenant, now)
        for_tenant.where(status: "completed").where(updated_at: ..now).group(:transaction_type).maximum(:updated_at)
      end

      def connections_for(counts, last_success)
        BillingTransaction::TRANSACTION_TYPES.index_with do |type|
          connection_for(type, counts, last_success)
        end
      end

      def connection_for(type, counts, last_success)
        completed = counts.fetch([ type, "completed" ], 0)
        failed = counts.fetch([ type, "failed" ], 0)
        pending = counts.fetch([ type, "pending" ], 0)
        {
          transaction_type: type,
          status: connection_status(completed, failed, pending),
          last_success_at: last_success[type],
          completed_24h: completed,
          failed_24h: failed,
          pending_24h: pending,
          error_rate_24h: error_rate(completed, failed),
          average_latency_ms: nil,
          latency_available: false
        }
      end

      def connection_status(completed, failed, pending)
        return "unknown" if (completed + failed).zero?
        return "down" if completed.zero?
        return "up" if failed.zero? && pending.zero?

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
