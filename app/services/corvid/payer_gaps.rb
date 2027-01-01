# frozen_string_literal: true

module Corvid
  class PayerGaps
    Gap = Data.define(
      :status, :measure_identifier, :payer_identifier, :period_start_on,
      :period_end_on, :received_at, :member_token, :patient_identifier, :list_id
    ) do
      def inspect
        "#<#{self.class.name} status=#{status.inspect} measure=#{measure_identifier.inspect} payer=#{payer_identifier.inspect} period=#{period_start_on}..#{period_end_on} received_at=#{received_at.inspect} list_id=#{list_id.inspect}>"
      end

      alias_method :to_s, :inspect

      def pretty_print(q) = q.text(inspect)
    end

    class << self
      def record!(payer_identifier:, period_start_on:, period_end_on:, received_at:,
                  source_kind:, source_version:, gaps:,
                  facility_identifier: TenantContext.current_facility_identifier)
        require_tenant!
        raise ArgumentError, "gaps must be an Array" unless gaps.is_a?(::Array)

        PayerGapList.transaction(requires_new: true) do
          list = PayerGapList.create!(
            facility_identifier:,
            payer_identifier:, period_start_on:, period_end_on:, received_at:,
            source_kind:, source_version:
          )
          gaps.each { |attrs| create_gap!(list, attrs) }
          list
        end
      end

      # [] means no gap is recorded, never that the patient has none.
      def current_for(patient_identifier, on:)
        require_tenant!
        raise ArgumentError, "token is not acceptable" unless patient_identifier.instance_of?(::String) &&
                                                              PayerGap.identifier?(patient_identifier)
        raise ArgumentError, "on must be a Date" unless on.instance_of?(::Date) && PayerGapList.calendar_date(on)

        current_rows(patient_identifier, on).map { |row| value_for(row, on) }
      end

      private

      def require_tenant!
        tenant = TenantContext.current_tenant_identifier
        return if PayerGapList.ascii_text?(tenant) && !tenant.strip.empty?

        raise MissingTenantContextError, "current_tenant_identifier not set"
      end

      def create_gap!(list, attrs)
        raise ArgumentError, "each gap must be a Hash" unless attrs.is_a?(::Hash)

        list.gaps.create!(
          facility_identifier: list.facility_identifier,
          measure_identifier: attrs[:measure_identifier],
          member_token: attrs[:member_token],
          status: attrs[:status],
          patient_identifier: attrs[:patient_identifier]
        )
      end

      def current_rows(patient_identifier, on)
        tenant = TenantContext.current_tenant_identifier
        latest = PayerGapList.where(tenant_identifier: tenant, period_start_on: ..on)
                             .select("DISTINCT ON (facility_identifier, payer_identifier, period_start_on, period_end_on) id")
                             .order(Arel.sql("facility_identifier, payer_identifier, period_start_on, period_end_on, received_at DESC, id DESC"))
        lists = PayerGapList.table_name
        PayerGap.where(tenant_identifier: tenant).joins(:list).merge(PayerGapList.where(tenant_identifier: tenant))
                .where(patient_identifier:, payer_gap_list_id: latest)
                .select("#{PayerGap.table_name}.*, #{lists}.payer_identifier AS list_payer_identifier, " \
                        "#{lists}.period_start_on AS list_period_start_on, #{lists}.period_end_on AS list_period_end_on, " \
                        "#{lists}.received_at AS list_received_at, #{later_overlapping_sql(on)} AS later_overlapping")
      end

      def later_overlapping_sql(on)
        t = PayerGapList.table_name
        sql = "EXISTS (SELECT 1 FROM #{t} m WHERE m.tenant_identifier = ? AND m.tenant_identifier = #{t}.tenant_identifier " \
              "AND m.payer_identifier = #{t}.payer_identifier AND (m.facility_identifier = #{t}.facility_identifier " \
              "OR m.facility_identifier IS NULL OR #{t}.facility_identifier IS NULL) " \
              "AND m.period_start_on <= #{t}.period_end_on AND m.period_end_on >= #{t}.period_start_on AND m.period_start_on <= ? " \
              "AND (m.received_at > #{t}.received_at OR (m.received_at = #{t}.received_at AND m.id > #{t}.id)))"
        PayerGapList.sanitize_sql_array([ sql, TenantContext.current_tenant_identifier, on ])
      end

      def value_for(row, on)
        period_end_on = as_date(row.list_period_end_on)
        stale = on > period_end_on || ActiveModel::Type::Boolean.new.cast(row.later_overlapping)
        Gap.new(
          status: (stale ? "stale" : row.status),
          measure_identifier: row.measure_identifier, payer_identifier: row.list_payer_identifier,
          period_start_on: as_date(row.list_period_start_on), period_end_on:,
          received_at: row.list_received_at, member_token: row.member_token,
          patient_identifier: row.patient_identifier, list_id: row.payer_gap_list_id
        )
      end

      def as_date(value) = value.is_a?(::Date) ? value : ::Date.iso8601(value.to_s)
    end
  end
end
