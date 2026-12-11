# frozen_string_literal: true

module Corvid
  # corvid#122: record CSC and 105(l) lease costs and summarise a reporting
  # period. Track and report only. Totals are integer cents added in Ruby.
  # A missing amount stays nil. No reimbursement, indirect-cost rate, CSC or
  # 105(l) formula, or proration.
  class IsdeaaCostService
    ROW_FIELDS = [
      :cost_type,
      :program_identifier,
      :facility_identifier,
      :amount_cents,
      :period_start,
      :period_end
    ].freeze
    GROUP_FIELDS = {
      "csc" => [ :program_identifier, :facility_identifier ],
      "lease_105l" => [ :facility_identifier, :program_identifier ]
    }.freeze

    class << self
      def record_entry!(tenant:, **attributes)
        require_explicit_tenant!(tenant)
        TenantContext.with_tenant(tenant) do
          IsdeaaCostEntry.create!(attributes.merge(tenant_identifier: tenant))
        end
      end

      def period_summary(tenant:, period_start:, period_end:)
        require_explicit_tenant!(tenant)
        start_on, end_on = summary_bounds(period_start, period_end)
        TenantContext.with_tenant(tenant) { summarize(tenant, start_on, end_on) }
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

      def summary_bounds(period_start, period_end)
        start_on = period_date!(period_start)
        end_on = period_date!(period_end)
        raise ArgumentError, "period_end is before period_start" if end_on < start_on

        [ start_on, end_on ]
      end

      def period_date!(value)
        parsed = IsdeaaCostEntry.calendar_date(value)
        raise ArgumentError, "period is not a calendar date" if parsed.nil?

        parsed
      end

      def summarize(tenant, start_on, end_on)
        inside, straddling = split_rows(standing_rows(tenant), start_on, end_on)
        {
          tenant: tenant,
          period_start: start_on,
          period_end: end_on,
          excluded_straddling_count: straddling.size,
          csc: section_for("csc", inside),
          lease_105l: section_for("lease_105l", inside)
        }
      end

      # Explicit tenant filter, not only the default scope. An enclosing
      # scoping block must not widen the read.
      def standing_rows(tenant)
        IsdeaaCostEntry.unscoped.where(tenant_identifier: tenant).not_superseded.pluck(*ROW_FIELDS).map do |values|
          ROW_FIELDS.zip(values).to_h
        end
      end

      def split_rows(rows, start_on, end_on)
        inside = []
        straddling = []
        rows.each { |row| classify_row(row, start_on, end_on, inside, straddling) }
        [ inside, straddling ]
      end

      def classify_row(row, start_on, end_on, inside, straddling)
        return unless overlaps?(row, start_on, end_on)

        if wholly_inside?(row, start_on, end_on)
          inside << row
        else
          straddling << row
        end
      end

      def overlaps?(row, start_on, end_on)
        row[:period_start] <= end_on && row[:period_end] >= start_on
      end

      def wholly_inside?(row, start_on, end_on)
        row[:period_start] >= start_on && row[:period_end] <= end_on
      end

      def section_for(cost_type, rows)
        typed = rows.select { |row| row[:cost_type] == cost_type }
        tally(typed).merge(groups: groups_for(cost_type, typed))
      end

      def groups_for(cost_type, rows)
        fields = GROUP_FIELDS.fetch(cost_type)
        rows.group_by { |row| fields.map { |field| row[field] } }
            .sort_by { |key, _group_rows| key.map(&:to_s) }
            .map { |key, group_rows| group_for(fields, key, group_rows) }
      end

      def group_for(fields, key, rows)
        fields.zip(key).to_h.merge(tally(rows))
      end

      def tally(rows)
        missing = rows.count { |row| row[:amount_cents].nil? }
        {
          status: tally_status(rows, missing),
          entry_count: rows.size,
          missing_amount_count: missing,
          total_cents: tally_total(rows, missing)
        }
      end

      def tally_status(rows, missing)
        return "missing" if rows.empty?
        return "incomplete" if missing.positive?

        "complete"
      end

      def tally_total(rows, missing)
        return if rows.empty? || missing.positive?

        rows.reduce(0) { |total, row| total + row[:amount_cents] }
      end
    end
  end
end
