# frozen_string_literal: true

require "bigdecimal"
require "csv"
require "json"

module Corvid
  # Generates audit-ready overpayment reports from persisted analysis rows.
  # Three output shapes — Hash (summary/detail), CSV, JSON — all built from
  # each obligation's most recent PrcOverpaymentAnalysis so a re-analysis
  # at a higher confidence supersedes earlier estimates without losing
  # history (the analyses table keeps prior rows for audit).
  #
  # Every detail row carries the provenance fields auditors and recovery
  # counterparties need to answer "where does this number come from?":
  # analyzer_version, rate_source, rate_source_release, source_file.
  #
  # Recoverable-now overpayments (recovery_confidence = "clear") are
  # reported separately from stub-estimate ("stub_estimate") so a tribal
  # council never confuses directional dollars with collectable dollars.
  #
  # Money fields are emitted to CSV/JSON as fixed-point decimal strings
  # (e.g., "42000.00"), never BigDecimal#to_s scientific notation —
  # that form would silently break audit-tool ingestion and rounding-
  # sensitive recovery math downstream.
  module PrcOverpaymentReportService
    # Latest analysis currency_iso disagrees with the obligation. Raised by
    # summary and to_csv_summary only. to_audit_packet and to_json_export
    # keep the row-based path and do not check yet. The message names
    # obligation ids and a count — never amounts — so a fail-closed report
    # cannot leak figures that were not summed.
    class CurrencyMismatchError < StandardError; end

    SUMMARY_CSV_HEADERS = %w[
      fiscal_year vendor_id payment_system currency
      obligations_count
      total_billed total_paid total_medicare_equivalent
      total_overpayment_known total_overpayment_excluded_stub
    ].freeze

    DETAIL_CSV_HEADERS = %w[
      obligation_id fiscal_year service_date vendor_id procedure_code
      payment_system recovery_confidence currency
      billed_amount paid_amount medicare_equivalent overpayment
      analyzer_version rate_source rate_source_release
      source_file analyzed_at
    ].freeze

    MONEY_KEYS = %i[
      billed_amount paid_amount medicare_equivalent overpayment
      total_billed total_paid total_medicare_equivalent
      total_overpayment_known total_overpayment_excluded_stub
      billed paid
    ].freeze

    # Shared with detail's ORDER BY and the summary window so first-appearance
    # order of SQL groups matches group_by over detail rows.
    DETAIL_ORDER_SQL = "corvid_prc_obligations.fiscal_year ASC NULLS LAST, " \
                       "corvid_prc_obligations.vendor_id ASC NULLS LAST, " \
                       "corvid_prc_overpayment_analyses.payment_system ASC NULLS LAST, " \
                       "corvid_prc_obligations.obligation_id ASC"

    # How many mismatched obligation ids to name. The error still fires if
    # more exist; the message just stops listing them and reports the total.
    CURRENCY_MISMATCH_ID_LIMIT = 10

    # Case-insensitive, NULL-safe comparison of the latest analysis currency
    # to the obligation currency. UPPER(NULL) is NULL, and IS DISTINCT FROM
    # still treats a one-sided NULL as a mismatch (`<>` would drop it).
    # Both-NULL is not a mismatch. The reported group currency stays the
    # obligation's currency_iso as stored.
    CURRENCY_MISMATCH_PREDICATE_SQL = (
      "UPPER(corvid_prc_overpayment_analyses.currency_iso) IS DISTINCT FROM " \
      "UPPER(corvid_prc_obligations.currency_iso)"
    ).freeze

    # select_rows column order from #fine_group_sql. Indexes are the contract
    # between that SELECT list and #fine_group_from_row.
    FINE_GROUP_ROW = {
      fiscal_year: 0,
      vendor_id: 1,
      payment_system: 2,
      currency: 3,
      recovery_confidence: 4,
      rate_source: 5,
      stub_release: 6,
      count: 7,
      billed_cents: 8,
      paid_cents: 9,
      medicare_cents: 10,
      overpayment_cents: 11,
      min_pos: 12,
      currency_mismatch: 13
    }.freeze

    class << self
      # Aggregate totals across the filtered analysis set, with breakdowns
      # by payment_system, vendor, and fiscal_year.
      #
      # Computed from a SQL aggregate of the filtered latest analyses, not
      # from detail rows. A currency mismatch is flagged in that same
      # statement. The audit packet and JSON export keep their own
      # in-memory snapshot via summary_from_rows and do not check yet.
      def summary(tenant:, **filters)
        with_latest_analyses(tenant: tenant, **filters) do |scope|
          summary_from_fine_groups(load_fine_groups(scope))
        end
      end

      # One hash per analyzed obligation. Uses the most recent analysis
      # row per obligation so reanalysis at higher confidence supersedes
      # earlier estimates. Output is deterministically ordered by
      # (fiscal_year, vendor_id, payment_system, obligation_id) so that
      # two exports of unchanged data produce byte-identical artifacts —
      # diffs of the report itself are then meaningful audit signal.
      #
      # `fiscal_year:` filters on the federal-fiscal-year column; `year:`
      # is accepted as a deprecated alias for callers that pre-date the
      # rename, since calendar/fiscal ambiguity matters in PRC.
      def detail(tenant:, fiscal_year: nil, year: nil, vendor_id: nil, payment_system: nil, recovery_confidence: nil)
        with_latest_analyses(
          tenant: tenant,
          fiscal_year: fiscal_year,
          year: year,
          vendor_id: vendor_id,
          payment_system: payment_system,
          recovery_confidence: recovery_confidence
        ) do |scope|
          scope
            .includes(:prc_obligation)
            .order(Arel.sql(DETAIL_ORDER_SQL))
            .map { |a| detail_row(a) }
        end
      end

      # CSV summary emits only recoverable rows by default — never mixes
      # stub-derived dollars into council-facing totals. Set
      # `include_legacy_stub: true` for a forensic export that includes
      # the legacy stub_estimate column (always zero in the recoverable
      # bucket; populated only when the include_legacy_stub flag is set).
      def to_csv_summary(tenant:, include_legacy_stub: false, **filters)
        with_latest_analyses(tenant: tenant, **filters) do |scope|
          csv_summary_from_fine_groups(
            load_fine_groups(scope),
            include_legacy_stub: include_legacy_stub
          )
        end
      end

      # CSV detail emits only recoverable rows by default. Exceptions
      # are inspected via `to_csv_exceptions` for the ops backlog —
      # the two artifacts have different audiences and shouldn't be
      # mixed into one file.
      def to_csv_detail(tenant:, include_legacy_stub: false, **filters)
        csv_detail_from_rows(detail(tenant: tenant, **filters), include_legacy_stub: include_legacy_stub)
      end

      # Operations-facing backlog: every non-recoverable analyzed
      # obligation, with the reason it fell out of the recoverable
      # bucket. No dollar totals — these are work items, not money.
      EXCEPTIONS_CSV_HEADERS = %w[
        obligation_id fiscal_year service_date vendor_id procedure_code
        payment_system recovery_confidence rate_source currency
        reason
        analyzer_version rate_source_release source_file analyzed_at
      ].freeze

      def to_csv_exceptions(tenant:, **filters)
        csv_exceptions_from_rows(detail(tenant: tenant, **filters))
      end

      # Audit packet: the council-facing / IHS-auditor bundle. Returns a
      # Hash<String, String> mapping filename to content so the caller
      # owns zipping / signing / shipping. All four artifacts are built
      # from a single in-memory row snapshot taken at the top of this
      # method; without that, a write landing between calls could let
      # methodology.json's recoverable count disagree with the row count
      # in detail.csv — unacceptable for an auditor-facing bundle that
      # claims provenance integrity.
      #
      # The methodology.json manifest pins, at the time of the export,
      # the analyzer versions and CMS rate-source releases that
      # contributed dollars, plus the recoverable-rule constants. An
      # auditor reading the packet in 2030 can answer "what was the
      # rule at the time of this packet?" without digging into git.
      def to_audit_packet(tenant:, **filters)
        rows = detail(tenant: tenant, **filters)
        recoverable_rows = rows.select { |r| Corvid::RecoverableRule.recoverable?(r) }
        exception_rows = rows - recoverable_rows

        {
          "summary.csv" => csv_summary_from_rows(rows, include_legacy_stub: false),
          "detail.csv" => csv_detail_from_rows(rows, include_legacy_stub: false),
          "exceptions.csv" => csv_exceptions_from_rows(rows),
          "methodology.json" => methodology_manifest(
            tenant: tenant, filters: filters,
            recoverable_rows: recoverable_rows, exception_rows: exception_rows
          )
        }
      end

      # JSON export defaults to recoverable-only detail so naive integrators
      # can't surface stub-derived dollars by walking the body. Summary
      # always carries the two-bucket structure (recoverable + exceptions).
      # Set `include_legacy_stub: true` for the forensic payload that
      # includes every analyzed row in `detail`.
      def to_json_export(tenant:, include_legacy_stub: false, **filters)
        rows = detail(tenant: tenant, **filters)
        detail_rows = include_legacy_stub ? rows : rows.select { |r| Corvid::RecoverableRule.recoverable?(r) }
        {
          tenant: tenant,
          generated_at: Time.current.iso8601,
          filters: filters.compact,
          summary: serialize_money(summary_from_rows(rows)),
          detail: detail_rows.map { |r| serialize_money(r) }
        }.to_json
      end

      private

      # Build summary CSV from a pre-fetched row set. Same logic as
      # to_csv_summary but doesn't hit the DB — used by to_audit_packet
      # to share one snapshot across all four artifacts.
      def csv_summary_from_rows(all_rows, include_legacy_stub:)
        rows = include_legacy_stub ? all_rows : all_rows.select { |r| Corvid::RecoverableRule.recoverable?(r) }
        groups = rows.group_by { |r| [ r[:fiscal_year], r[:vendor_id], r[:payment_system], r[:currency] ] }
                     .sort_by { |key, _| key.map { |v| v.to_s } }

        CSV.generate do |csv|
          csv << SUMMARY_CSV_HEADERS
          groups.each do |(fy, vendor, system, currency), group|
            recoverable_rows = group.select { |r| Corvid::RecoverableRule.recoverable?(r) }
            stub_rows = group.reject { |r| Corvid::RecoverableRule.recoverable?(r) }
            stub_total = sum_money(stub_rows, :overpayment) || Money.new(0, currency || "USD")
            csv << [
              fy, vendor, system, currency, recoverable_rows.size,
              fmt_money(sum_money(recoverable_rows, :billed_amount)),
              fmt_money(sum_money(recoverable_rows, :paid_amount)),
              fmt_money(sum_money(recoverable_rows, :medicare_equivalent)),
              fmt_money(sum_money(recoverable_rows, :overpayment)),
              fmt_money(stub_total)
            ]
          end
        end
      end

      def csv_detail_from_rows(all_rows, include_legacy_stub:)
        rows = include_legacy_stub ? all_rows : all_rows.select { |r| Corvid::RecoverableRule.recoverable?(r) }
        CSV.generate do |csv|
          csv << DETAIL_CSV_HEADERS
          rows.each do |r|
            csv << DETAIL_CSV_HEADERS.map do |h|
              key = h.to_sym
              MONEY_KEYS.include?(key) ? fmt_money(r[key]) : r[key]
            end
          end
        end
      end

      def csv_exceptions_from_rows(all_rows)
        rows = all_rows.reject { |r| Corvid::RecoverableRule.recoverable?(r) }
        CSV.generate do |csv|
          csv << EXCEPTIONS_CSV_HEADERS
          rows.each do |r|
            csv << EXCEPTIONS_CSV_HEADERS.map do |h|
              key = h.to_sym
              if key == :reason
                exception_reason(r)
              else
                r[key]
              end
            end
          end
        end
      end

      # Provenance manifest for the audit packet. Lists every analyzer
      # version that contributed a row (so a single packet that mixes
      # phase_1.5 + phase_2 rows is self-documenting) and every
      # rate_source_release used in the recoverable bucket (the dollars
      # the auditor will actually try to verify). Also pins the rule
      # constants so the packet is interpretable years later even if the
      # engine widens its source set.
      def methodology_manifest(tenant:, filters:, recoverable_rows:, exception_rows:)
        analyzer_versions = (recoverable_rows + exception_rows).map { |r| r[:analyzer_version] }.compact.uniq.sort
        rate_releases = recoverable_rows.map { |r| r[:rate_source_release] }.compact.uniq.sort

        JSON.pretty_generate(
          tenant: tenant,
          generated_at: Time.current.iso8601,
          filters: filters.compact,
          analyzer_versions: analyzer_versions,
          rate_source_releases: rate_releases,
          rule: {
            recoverable_confidence: Corvid::RecoverableRule::RECOVERABLE_CONFIDENCE,
            recoverable_rate_sources: Corvid::RecoverableRule::RECOVERABLE_RATE_SOURCES.to_a
          },
          counts: {
            recoverable: recoverable_rows.size,
            exceptions: exception_rows.size
          }
        )
      end

      # Latest-analysis-per-obligation expressed as a Postgres DISTINCT ON
      # subquery. Embedding it in `WHERE id IN (...)` keeps the whole
      # detail() lookup a single round trip — no N+1 SELECT-per-obligation
      # and no Ruby-side roundtrip materializing every id. The id
      # tiebreaker keeps results deterministic when two analyses share
      # the same analyzed_at down to the microsecond.
      def latest_analysis_ids
        Corvid::PrcOverpaymentAnalysis
          .select(Arel.sql("DISTINCT ON (prc_obligation_id) corvid_prc_overpayment_analyses.id"))
          .order(Arel.sql("prc_obligation_id, analyzed_at DESC, id DESC"))
      end

      # Tenant context plus the filtered latest-analysis relation detail
      # uses. Callers must run the query inside the block: default_scope
      # reads the tenant when the relation is built.
      def with_latest_analyses(tenant:, fiscal_year: nil, year: nil, vendor_id: nil,
                               payment_system: nil, recovery_confidence: nil)
        Corvid::TenantContext.with_tenant(tenant) do
          yield latest_analysis_scope(
            fiscal_year: fiscal_year,
            year: year,
            vendor_id: vendor_id,
            payment_system: payment_system,
            recovery_confidence: recovery_confidence
          )
        end
      end

      def latest_analysis_scope(fiscal_year: nil, year: nil, vendor_id: nil,
                                payment_system: nil, recovery_confidence: nil)
        fy = fiscal_year || year
        scope = Corvid::PrcOverpaymentAnalysis
                  .joins(:prc_obligation)
                  .where(id: latest_analysis_ids)
        scope = scope.where(corvid_prc_obligations: { fiscal_year: fy }) if fy
        scope = scope.where(corvid_prc_obligations: { vendor_id: vendor_id }) if vendor_id
        scope = scope.where(payment_system: payment_system) if payment_system
        scope = scope.where(recovery_confidence: recovery_confidence) if recovery_confidence
        scope
      end

      # Fail closed before any Money is built. The flag shares the aggregate
      # snapshot, so a mismatch committed between a pre-check and the sum
      # cannot be totaled under the obligation currency. Names are a second
      # statement, and only after a flag: the first 10 obligation ids sorted,
      # plus the total number of mismatched obligations, and no amounts.
      def raise_on_currency_mismatch!(scope, rows)
        return unless rows.any? { |row| fine_group_currency_mismatch?(row) }

        ids, total = mismatched_obligation_names(scope)
        raise CurrencyMismatchError, currency_mismatch_message(ids, total)
      end

      def fine_group_currency_mismatch?(row)
        ensure_fine_group_width!(row)
        strict_boolean!(row[FINE_GROUP_ROW[:currency_mismatch]])
      end

      def ensure_fine_group_width!(row)
        return if row.length == FINE_GROUP_ROW.size

        raise ArgumentError, "fine-group aggregate returned #{row.length} columns"
      end

      def mismatched_obligation_names(scope)
        rows = mismatched_obligation_rows(scope)
        return [ [], nil ] if rows.empty?

        ids = rows.map { |row| row[0].to_s }.sort
        total = exact_integer!(rows.first[1], allow_nil: false)
        [ ids, total ]
      end

      def mismatched_obligation_rows(scope)
        Corvid::PrcOverpaymentAnalysis.with_connection do |connection|
          connection.select_rows(mismatched_obligation_sql(scope))
        end
      end

      # One statement: the window count is every mismatched obligation, and
      # LIMIT keeps the named ids to the first page in obligation_id order.
      def mismatched_obligation_sql(scope)
        inner = scope
                  .where(Arel.sql(CURRENCY_MISMATCH_PREDICATE_SQL))
                  .select(Arel.sql("corvid_prc_obligations.obligation_id AS obligation_id"))
                  .to_sql
        <<~SQL.squish
          SELECT obligation_id, COUNT(*) OVER () AS mismatch_count
          FROM (#{inner}) AS mismatched_obligations
          ORDER BY obligation_id ASC
          LIMIT #{CURRENCY_MISMATCH_ID_LIMIT.to_i}
        SQL
      end

      def currency_mismatch_message(ids, total)
        if ids.empty?
          "latest analysis currency_iso differs from the obligation"
        else
          "latest analysis currency_iso differs from the obligation for " \
            "#{total} obligation(s), first #{ids.size}: #{ids.join(', ')}"
        end
      end

      def load_fine_groups(scope)
        rows = Corvid::PrcOverpaymentAnalysis.with_connection do |connection|
          connection.select_rows(fine_group_sql(scope))
        end
        raise_on_currency_mismatch!(scope, rows)
        rows.map { |row| fine_group_from_row(row) }
      end

      # One row per fine key, with the position of that group's first detail
      # row. SUM of an all-NULL money column is NULL and must stay nil.
      def fine_group_sql(scope)
        inner = scope.select(Arel.sql(ranked_analysis_select_sql)).to_sql
        <<~SQL.squish
          SELECT fiscal_year, vendor_id, payment_system, currency_iso,
                 recovery_confidence, rate_source, stub_release,
                 COUNT(*) AS obligations_count,
                 SUM(billed_amount_cents) AS billed_cents,
                 SUM(paid_amount_cents) AS paid_cents,
                 SUM(medicare_equivalent_cents) AS medicare_cents,
                 SUM(overpayment_cents) AS overpayment_cents,
                 MIN(pos) AS min_pos,
                 BOOL_OR(currency_mismatch) AS currency_mismatch
          FROM (#{inner}) AS ranked_analyses
          GROUP BY fiscal_year, vendor_id, payment_system, currency_iso,
                   recovery_confidence, rate_source, stub_release
        SQL
      end

      def ranked_analysis_select_sql
        <<~SQL.squish
          corvid_prc_obligations.fiscal_year AS fiscal_year,
          corvid_prc_obligations.vendor_id AS vendor_id,
          corvid_prc_overpayment_analyses.payment_system AS payment_system,
          corvid_prc_obligations.currency_iso AS currency_iso,
          corvid_prc_overpayment_analyses.recovery_confidence AS recovery_confidence,
          corvid_prc_overpayment_analyses.rate_source AS rate_source,
          starts_with(
            COALESCE(corvid_prc_overpayment_analyses.rate_source_release, ''),
            'stub'
          ) AS stub_release,
          corvid_prc_obligations.billed_amount_cents AS billed_amount_cents,
          corvid_prc_obligations.paid_amount_cents AS paid_amount_cents,
          corvid_prc_overpayment_analyses.medicare_equivalent_cents AS medicare_equivalent_cents,
          corvid_prc_overpayment_analyses.overpayment_cents AS overpayment_cents,
          ROW_NUMBER() OVER (ORDER BY #{DETAIL_ORDER_SQL}) AS pos,
          #{CURRENCY_MISMATCH_PREDICATE_SQL} AS currency_mismatch
        SQL
      end

      def fine_group_from_row(row)
        ensure_fine_group_width!(row)

        {
          fiscal_year: exact_integer!(row[FINE_GROUP_ROW[:fiscal_year]], allow_nil: true),
          vendor_id: row[FINE_GROUP_ROW[:vendor_id]],
          payment_system: row[FINE_GROUP_ROW[:payment_system]],
          currency: row[FINE_GROUP_ROW[:currency]],
          recovery_confidence: row[FINE_GROUP_ROW[:recovery_confidence]],
          rate_source: row[FINE_GROUP_ROW[:rate_source]],
          stub_release: strict_boolean!(row[FINE_GROUP_ROW[:stub_release]]),
          count: exact_positive_integer!(row[FINE_GROUP_ROW[:count]]),
          billed_cents: exact_integer!(row[FINE_GROUP_ROW[:billed_cents]], allow_nil: true),
          paid_cents: exact_integer!(row[FINE_GROUP_ROW[:paid_cents]], allow_nil: true),
          medicare_cents: exact_integer!(row[FINE_GROUP_ROW[:medicare_cents]], allow_nil: true),
          overpayment_cents: exact_integer!(row[FINE_GROUP_ROW[:overpayment_cents]], allow_nil: true),
          min_pos: exact_positive_integer!(row[FINE_GROUP_ROW[:min_pos]]),
          currency_mismatch: strict_boolean!(row[FINE_GROUP_ROW[:currency_mismatch]])
        }
      end

      # PostgreSQL numeric arrives as BigDecimal. Refuse a fractional part
      # instead of rounding, and refuse Float so cents cannot drift.
      # Messages name the failure and not the amount.
      def exact_integer!(value, allow_nil:)
        return nil if value.nil? && allow_nil
        raise ArgumentError, "missing integer value" if value.nil?

        case value
        when Integer
          value
        when BigDecimal
          integer_from_decimal!(value)
        when String
          integer_from_decimal!(BigDecimal(value))
        else
          raise ArgumentError, "money and counts must be exact integers, got #{value.class}"
        end
      end

      def integer_from_decimal!(decimal)
        truncated = decimal.truncate
        raise ArgumentError, "fractional money sum" unless decimal == truncated

        integer = truncated.to_i
        raise ArgumentError, "money sum is not an exact integer" unless BigDecimal(integer) == decimal

        integer
      end

      def exact_positive_integer!(value)
        integer = exact_integer!(value, allow_nil: false)
        raise ArgumentError, "expected a positive integer" unless integer.positive?

        integer
      end

      def strict_boolean!(value)
        case value
        when true then true
        when false then false
        when "t", "true" then true
        when "f", "false" then false
        else
          raise ArgumentError, "expected boolean stub flag, got #{value.class}"
        end
      end

      def recoverable_group?(group)
        Corvid::RecoverableRule.recoverable?(
          recovery_confidence: group[:recovery_confidence],
          rate_source: group[:rate_source]
        )
      end

      # Stand-in release: exception_reason only checks that a stub_estimate
      # release starts with "stub". The flag is that check, already done in SQL.
      def group_exception_reason(group)
        exception_reason(
          recovery_confidence: group[:recovery_confidence],
          rate_source_release: group[:stub_release] ? "stub" : nil
        )
      end

      def ordered_fine_groups(groups)
        groups.sort_by { |group| group[:min_pos] }
      end

      # Same keys, sort, and nil-vs-zero rules as summary_from_rows. Counts
      # are the summed COUNT(*), and each money total is one Money built
      # from integer cents in the group currency.
      def summary_from_fine_groups(groups)
        ordered = ordered_fine_groups(groups)
        recoverable = ordered.select { |group| recoverable_group?(group) }
        exceptions = ordered.reject { |group| recoverable_group?(group) }

        {
          obligations_analyzed: sum_counts(ordered),
          recoverable: {
            count: sum_counts(recoverable),
            by_currency: recoverable.group_by { |group| group[:currency] }
                                    .map { |iso, bucket| currency_totals_from_groups(iso, bucket) },
            by_payment_system: group_totals_from_groups(recoverable, :payment_system),
            by_vendor: group_totals_from_groups(recoverable, :vendor_id),
            by_year: group_totals_from_groups(recoverable, :fiscal_year)
          },
          exceptions: {
            count: sum_counts(exceptions),
            by_reason: exceptions.group_by { |group| group_exception_reason(group) }
                                 .transform_values { |bucket| sum_counts(bucket) }
                                 .sort_by { |_, n| -n }
                                 .to_h
          }
        }
      end

      def currency_totals_from_groups(iso, groups)
        zero = Money.new(0, iso) if iso
        {
          currency: iso,
          obligations: sum_counts(groups),
          total_billed: money_from_cents(sum_group_cents(groups, :billed_cents), iso),
          total_paid: money_from_cents(sum_group_cents(groups, :paid_cents), iso),
          total_medicare_equivalent: money_from_cents(sum_group_cents(groups, :medicare_cents), iso),
          total_overpayment_known: money_from_cents(sum_group_cents(groups, :overpayment_cents), iso),
          total_overpayment_excluded_stub: zero
        }
      end

      def group_totals_from_groups(groups, key)
        groups.group_by { |group| [ group[key], group[:currency] ] }.map do |(value, currency), bucket|
          {
            key => value,
            currency: currency,
            obligations: sum_counts(bucket),
            billed: money_from_cents(sum_group_cents(bucket, :billed_cents), currency),
            paid: money_from_cents(sum_group_cents(bucket, :paid_cents), currency),
            overpayment: money_from_cents(sum_group_cents(bucket, :overpayment_cents), currency)
          }
        end
      end

      # Same grouping and sort as csv_summary_from_rows. Default mode keeps
      # only recoverable groups; legacy mode also emits non-recoverable
      # groups, whose overpayment lands in total_overpayment_excluded_stub
      # (zero money when every value is nil).
      def csv_summary_from_fine_groups(groups, include_legacy_stub:)
        ordered = ordered_fine_groups(groups)
        rows = include_legacy_stub ? ordered : ordered.select { |group| recoverable_group?(group) }
        buckets = rows.group_by { |group| [ group[:fiscal_year], group[:vendor_id], group[:payment_system], group[:currency] ] }
                      .sort_by { |key, _| key.map { |value| value.to_s } }

        CSV.generate do |csv|
          csv << SUMMARY_CSV_HEADERS
          buckets.each do |(fy, vendor, system, currency), group|
            recoverable = group.select { |row| recoverable_group?(row) }
            stub = group.reject { |row| recoverable_group?(row) }
            stub_total = money_from_cents(sum_group_cents(stub, :overpayment_cents), currency) ||
                         Money.new(0, currency || "USD")
            csv << [
              fy, vendor, system, currency, sum_counts(recoverable),
              fmt_money(money_from_cents(sum_group_cents(recoverable, :billed_cents), currency)),
              fmt_money(money_from_cents(sum_group_cents(recoverable, :paid_cents), currency)),
              fmt_money(money_from_cents(sum_group_cents(recoverable, :medicare_cents), currency)),
              fmt_money(money_from_cents(sum_group_cents(recoverable, :overpayment_cents), currency)),
              fmt_money(stub_total)
            ]
          end
        end
      end

      def sum_counts(groups)
        groups.sum { |group| group[:count] }
      end

      # Nil when every group total is nil (all-NULL column). Zero is kept.
      def sum_group_cents(groups, key)
        values = groups.filter_map { |group| group[key] }
        return nil if values.empty?

        values.sum
      end

      def money_from_cents(cents, iso)
        return nil if cents.nil?
        raise ArgumentError, "missing currency for money total" if iso.nil?

        Money.new(cents, iso)
      end

      # Two-bucket summary: the `recoverable` block carries dollar
      # totals computed strictly over rows that pass
      # Corvid::RecoverableRule (clear confidence + real rate source).
      # The `exceptions` block enumerates everything else without
      # dollar totals — counts and reasons only — so it's clear at a
      # glance that those obligations are operational backlog (need
      # dictionary update, real rate ingest, etc.), not citation-ready
      # demand-letter dollars.
      #
      # Within `recoverable`, rows still partition by currency (per
      # ADR 0004 — no auto-FX). Within `exceptions`, rows are grouped
      # by the reason they're not recoverable.
      def summary_from_rows(rows)
        recoverable_rows = rows.select { |r| Corvid::RecoverableRule.recoverable?(r) }
        exception_rows = rows - recoverable_rows

        {
          obligations_analyzed: rows.size,
          recoverable: {
            count: recoverable_rows.size,
            by_currency: recoverable_rows.group_by { |r| r[:currency] }.map { |iso, group| currency_totals(iso, group) },
            by_payment_system: group_totals(recoverable_rows, :payment_system),
            by_vendor: group_totals(recoverable_rows, :vendor_id),
            by_year: group_totals(recoverable_rows, :fiscal_year)
          },
          exceptions: {
            count: exception_rows.size,
            by_reason: exception_rows.group_by { |r| exception_reason(r) }
                                     .transform_values(&:size)
                                     .sort_by { |_, n| -n }
                                     .to_h
          }
        }
      end

      # Recoverable-bucket totals carry the full money roll-up. The
      # column total_overpayment_excluded_stub is the dollars-in-the-
      # exceptions-bucket figure: zero in the council-facing default
      # mode (recoverable rows by definition exclude stub) and
      # populated only by the forensic CSV via include_legacy_stub.
      # New callers wanting the operational backlog should use
      # exceptions.count or to_csv_exceptions instead.
      def currency_totals(iso, rows)
        zero = Money.new(0, iso) if iso
        {
          currency: iso,
          obligations: rows.size,
          total_billed: sum_money(rows, :billed_amount),
          total_paid: sum_money(rows, :paid_amount),
          total_medicare_equivalent: sum_money(rows, :medicare_equivalent),
          total_overpayment_known: sum_money(rows, :overpayment),
          total_overpayment_excluded_stub: zero
        }
      end

      def exception_reason(row)
        confidence = row[:recovery_confidence].to_s
        case confidence
        when "stub_estimate"
          # Both stub paths in PrcOverpaymentAnalyzer set rate_source: :stub,
          # so it can't distinguish loaded canonical stub data from the
          # in-code fallback. rate_source_release is set only on the loaded
          # path (e.g., "stub_v1") and is nil for the fallback path.
          release = row[:rate_source_release].to_s
          release.start_with?("stub") ? "stub_data_loaded" : "stub_fallback"
        when "unmapped_procedure", "unmapped_facility", "no_rate_for_year",
             "missing_service_date"
          confidence
        when Corvid::RecoverableRule::RECOVERABLE_CONFIDENCE
          # Clear confidence but a rate_source outside the recoverable set
          # (e.g., a new analyzer label not yet whitelisted). Surface
          # explicitly so ops can decide whether to widen RECOVERABLE_RATE_SOURCES.
          "clear_non_real_source"
        else
          "unknown_#{confidence}"
        end
      end

      def detail_row(analysis)
        obligation = analysis.prc_obligation
        {
          obligation_id: obligation.obligation_id,
          fiscal_year: obligation.fiscal_year,
          service_date: obligation.service_date,
          vendor_id: obligation.vendor_id,
          procedure_code: obligation.procedure_code,
          payment_system: analysis.payment_system,
          recovery_confidence: analysis.recovery_confidence,
          currency: obligation.currency_iso,
          billed_amount: obligation.billed_amount,
          paid_amount: obligation.paid_amount,
          medicare_equivalent: analysis.medicare_equivalent,
          overpayment: analysis.overpayment,
          analyzer_version: analysis.analyzer_version,
          rate_source: analysis.rate_source,
          rate_source_release: analysis.rate_source_release,
          source_file: obligation.source_file,
          analyzed_at: analysis.analyzed_at
        }
      end

      # Sum a column of Money values across rows. Callers must hand us a
      # set that's already single-currency (we partition by currency
      # before summing). Mixed-currency input raises Money's bank error
      # by design — that's the loud-fail signal that something forgot
      # to bucket by ISO code.
      def sum_money(rows, key)
        values = rows.map { |r| r[key] }.compact
        return nil if values.empty?
        values.reduce(:+)
      end

      # Group breakdowns also partition by currency so the inner sums
      # are guaranteed single-currency.
      def group_totals(rows, key)
        rows.group_by { |r| [ r[key], r[:currency] ] }.map do |(value, currency), group|
          {
            key => value,
            currency: currency,
            obligations: group.size,
            billed: sum_money(group, :billed_amount),
            paid: sum_money(group, :paid_amount),
            overpayment: sum_money(group, :overpayment)
          }
        end
      end

      # Fixed-point amount string for a Money, with the right number of
      # decimal places for that currency — USD/CAD/SEK = 2 ("42000.00"),
      # JOD = 3 ("142.000"), JPY = 0 ("4200"). Reads the exponent from
      # the Money's currency rather than hardcoding 2 so subunit-aware
      # currencies serialize correctly. The currency code itself travels
      # separately in each row's `currency` field.
      def fmt_money(value)
        return nil if value.nil?
        if value.is_a?(Money)
          places = value.currency.exponent
          amount = value.amount
        else
          places = 2
          amount = BigDecimal(value.to_s)
        end
        s = amount.round(places).to_s("F")
        int, frac = s.split(".")
        frac = (frac || "").ljust(places, "0")[0, places]
        places.zero? ? int.to_s : "#{int}.#{frac}"
      end

      # Walks a hash/array tree, converting any Money values to fixed-point
      # strings before JSON encoding (ActiveSupport's encoder would otherwise
      # serialize Money via to_s, which is symbol-formatted and locale-y).
      def serialize_money(value)
        case value
        when Money
          fmt_money(value)
        when Hash
          value.each_with_object({}) do |(k, v), out|
            out[k] = serialize_money(v)
          end
        when Array
          value.map { |v| serialize_money(v) }
        else
          value
        end
      end
    end
  end
end
