# frozen_string_literal: true

module Corvid
  # Report only: never decides. No PHI or error text. "unknown" with no data.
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
      def require_explicit_tenant!(tenant)
        raise MissingTenantContextError, "tenant is required" if tenant.blank?

        ambient = TenantContext.current_tenant_identifier
        return if ambient.blank? || ambient == tenant

        raise CrossTenantAccessError, "ambient tenant does not match service tenant"
      end

      # Counts and max(created_at) only. Never loads a row or a PHI column.
      def window_aggregates(tenant, now)
        window = (now - WINDOW_HOURS.hours)..now
        TenantContext.with_tenant(tenant) do
          for_tenant = BillingTransaction.where(tenant_identifier: tenant)
          counts = for_tenant.where(created_at: window).group(:transaction_type, :status).count
          last_success = for_tenant.where(status: "completed").group(:transaction_type).maximum(:created_at)
          [ counts, last_success ]
        end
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
          status: connection_status(completed, failed),
          last_success_at: last_success[type],
          completed_24h: completed,
          failed_24h: failed,
          pending_24h: pending,
          error_rate_24h: error_rate(completed, failed),
          average_latency_ms: nil,
          latency_available: false
        }
      end

      def connection_status(completed, failed)
        return "unknown" if (completed + failed).zero?
        return "up" if failed.zero?
        return "down" if completed.zero?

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
