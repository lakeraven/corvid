# frozen_string_literal: true

module Corvid
  # Imports a PRC export file into corvid_prc_obligations + corvid_prc_payments,
  # idempotently: re-importing the same file does not duplicate rows; importing
  # a corrected version of an obligation refreshes its fields and reconciles
  # its payments (rows missing from the new export are deleted, so reversed
  # or removed payments don't drift from RPMS as source-of-truth).
  # Source-file provenance is recorded on every obligation.
  #
  # Reanalysis is a separate operation — `reanalyze` runs PrcOverpaymentAnalyzer
  # over imported obligations and appends a row to corvid_prc_overpayment_analyses
  # without deleting prior history.
  #
  # `import` raises MalformedExportError when the parsed file has no header,
  # so a wrong file type, truncated upload, or parser drift surfaces as a
  # noisy failure rather than a silent zero-row "success." Payments whose
  # obligation isn't in the same export are dropped, counted, and logged
  # (under the same "complete restatement" semantic as reconciliation).
  #
  # The result also flags data-quality signals without changing what is
  # imported: `duplicate_obligation_ids` / `duplicate_payment_ids` list ids
  # that occur more than once in the file (last record still wins), and
  # `rows_missing_date` counts O rows with no service_date plus P rows with
  # no paid_date. Each non-empty signal is logged once with the source file
  # and counts only (no id or patient values).
  #
  # ADR 0003: import never persists the RPMS patient number. A configured
  # vault adapter must implement resolve_patient; import is refused without
  # one. Each distinct stripped patient number of the last-record-wins
  # obligations is resolved before any write. Unresolved stored rows with a
  # patient number store a nil patient_identifier and are counted; blank
  # numbers skip the vault. Conflicting header facilities are malformed.
  module PrcImporter
    ANALYZER_VERSION = "phase_1.5"

    class MalformedExportError < StandardError; end
    NoVaultError = Corvid::PatientTokenizer::NoVaultError
    VaultError = Corvid::PatientTokenizer::VaultError

    class << self
      # Import a PRC export. `io_or_string` is whatever PrcReportParser.parse
      # accepts. `source_file` records provenance on each obligation row.
      def import(io_or_string, source_file:, adapter: Corvid.adapter)
        report = Corvid::PrcReportParser.parse(io_or_string)
        raise MalformedExportError, "PRC export missing header (source: #{source_file})" if report.header.nil?
        if conflicting_header_facilities?(report)
          raise MalformedExportError, "PRC export conflicting facility (source: #{source_file})"
        end

        facility = Corvid::PatientTokenizer.normalize(report.header.facility)
        raise MalformedExportError, "PRC export missing facility (source: #{source_file})" if facility.empty?

        tenant = Corvid::TenantContext.current_tenant_identifier
        raise Corvid::MissingTenantContextError, "current_tenant_identifier not set" unless tenant

        Corvid::PatientTokenizer.require_vault!(adapter)
        unique_obligations = last_record_wins(report.obligations, &:obligation_id)
        patient_tokens, unresolved_patients, rows_missing_patient_number =
          resolve_patient_tokens(unique_obligations, adapter: adapter, facility: facility)
        log_patient_token_signals(
          unresolved_patients, rows_missing_patient_number, source_file: source_file
        )

        imported_at = Time.current

        ::ActiveRecord::Base.transaction do
          obligation_counts = upsert_obligations(
            unique_obligations,
            tenant: tenant, facility: facility,
            source_file: source_file, imported_at: imported_at,
            patient_tokens: patient_tokens
          )

          oblig_pks_in_file = obligation_pks_for(report.obligations.map(&:obligation_id))
          payment_counts = reconcile_and_upsert_payments(
            report.payments,
            tenant: tenant,
            oblig_pks_in_file: oblig_pks_in_file,
            source_file: source_file
          )

          {
            obligations_imported: report.obligations.size,
            obligations_inserted: obligation_counts[:inserted],
            obligations_updated: obligation_counts[:updated],
            payments_parsed: report.payments.size,
            payments_imported: payment_counts[:imported],
            payments_dropped_orphan: payment_counts[:dropped_orphan],
            trailer_check: check_trailer(report, source_file: source_file),
            sub_cent_truncations: detect_sub_cent_truncations(report, source_file: source_file),
            **detect_duplicate_ids(report, source_file: source_file),
            rows_missing_date: count_rows_missing_date(report, source_file: source_file),
            unresolved_patients: unresolved_patients,
            rows_missing_patient_number: rows_missing_patient_number
          }
        end
      end

      # Money columns are integer-cents (USD has a 2-decimal subunit), so an
      # input like 185.0099 truncates to 18500 cents = $185.00. The fix is
      # to surface this in the result + log once, not to change rounding
      # semantics (downstream auditors would see different numbers).
      # Counts fields, not rows — three fields each carrying .0099 is
      # three signals of upstream sub-cent precision.
      SUB_CENT_OBLIGATION_FIELDS = %i[billed_amount paid_amount savings balance].freeze

      def detect_sub_cent_truncations(report, source_file:)
        count = 0
        report.obligations.each do |o|
          SUB_CENT_OBLIGATION_FIELDS.each do |f|
            count += 1 if sub_cent?(o.public_send(f))
          end
        end
        report.payments.each { |p| count += 1 if sub_cent?(p.amount) }

        if count.positive?
          Rails.logger.warn(
            "[PrcImporter] sub-cent precision truncated on #{count} field(s) " \
            "source=#{source_file} — upstream values with > 2 decimal places " \
            "are floored to integer cents"
          )
        end
        count
      end

      # In-file duplicate ids are imported last-record-wins (see
      # upsert_obligations); the result lists which ids collided so an earlier
      # row being overwritten is visible. The log line carries only the number
      # of duplicated obligation ids and payment ids plus the source file —
      # never an id value or patient number.
      def detect_duplicate_ids(report, source_file:)
        dup_obligations = duplicated_ids(report.obligations.map(&:obligation_id))
        dup_payments = duplicated_ids(report.payments.map(&:payment_id))

        if dup_obligations.any? || dup_payments.any?
          Rails.logger.warn(
            "[PrcImporter] duplicate ids in file source=#{source_file} — " \
            "duplicated_obligation_ids=#{dup_obligations.size} " \
            "duplicated_payment_ids=#{dup_payments.size} (last record wins)"
          )
        end
        { duplicate_obligation_ids: dup_obligations, duplicate_payment_ids: dup_payments }
      end

      # A nil id (short row) is not an id to report, and would make the
      # sort raise on a mixed nil/String array.
      def duplicated_ids(ids)
        ids.compact.tally.select { |_, n| n > 1 }.keys.sort
      end

      # Rows whose date failed to parse (or was blank) import with a nil
      # date; count them so a file full of unparseable dates is not a
      # silent success. The log line carries the count and source file only.
      def count_rows_missing_date(report, source_file:)
        count = report.obligations.count { |o| o.service_date.nil? } +
                report.payments.count { |p| p.paid_date.nil? }

        if count.positive?
          Rails.logger.warn(
            "[PrcImporter] #{count} row(s) missing a date " \
            "(O service_date / P paid_date) source=#{source_file}"
          )
        end
        count
      end

      def sub_cent?(value)
        return false if value.nil?
        v = BigDecimal(value.to_s)
        v != v.truncate(2)
      end

      # Compare the trailer's self-reported counts/total against what we
      # actually parsed. The trailer is upstream RPMS's integrity claim;
      # a mismatch usually means the file truncated in transit or an ETL
      # hop dropped rows. Pre-prod stance is warn-only — surface the
      # discrepancy in the result so the caller (and an oncall reader)
      # can see it, but don't raise and lock the import.
      #
      # Returns :ok / :mismatched / :missing.
      def check_trailer(report, source_file:)
        if report.trailer.nil?
          Rails.logger.warn(
            "[PrcImporter] trailer missing — no integrity check available " \
            "for source=#{source_file}"
          )
          return :missing
        end

        t = report.trailer
        parsed_total_paid = report.payments.sum { |p| p.amount || 0.to_d }
        discrepancies = []
        discrepancies << "obligation_count stated=#{t.obligation_count} parsed=#{report.obligations.size}" \
          if t.obligation_count && t.obligation_count != report.obligations.size
        discrepancies << "payment_count stated=#{t.payment_count} parsed=#{report.payments.size}" \
          if t.payment_count && t.payment_count != report.payments.size
        discrepancies << "total_paid stated=#{t.total_paid} parsed=#{parsed_total_paid}" \
          if t.total_paid && t.total_paid != parsed_total_paid

        if discrepancies.any?
          Rails.logger.warn(
            "[PrcImporter] trailer mismatch source=#{source_file} — " +
            discrepancies.join("; ")
          )
          :mismatched
        else
          :ok
        end
      end

      # Run PrcOverpaymentAnalyzer over every imported obligation in the
      # tenant; append one corvid_prc_overpayment_analyses row per obligation.
      # Existing analyses are preserved.
      def reanalyze(tenant:)
        analyses_written = 0

        Corvid::TenantContext.with_tenant(tenant) do
          analyzed_at = Time.current

          Corvid::PrcObligation.find_each do |obligation|
            result = analyze_one(obligation)
            next unless result

            Corvid::PrcOverpaymentAnalysis.create!(
              prc_obligation: obligation,
              analyzer_version: ANALYZER_VERSION,
              rate_source_release: result.rate_source_release,
              payment_system: result.payment_system&.to_s,
              rate_source: result.rate_source&.to_s,
              recovery_confidence: result.recovery_confidence.to_s,
              medicare_equivalent_cents: to_cents(result.medicare_equivalent),
              overpayment_cents: to_cents(result.overpayment),
              currency_iso: obligation.currency_iso,
              notes: result.notes,
              analyzed_at: analyzed_at
            )
            analyses_written += 1
          end
        end

        { analyses_written: analyses_written }
      end

      private

      def last_record_wins(records)
        records.group_by { |record| yield record }.map { |_, group| group.last }
      end

      def blank_patient_number?(value)
        Corvid::PatientTokenizer.normalize(value).empty?
      end

      def conflicting_header_facilities?(report)
        report.headers.map { |header| Corvid::PatientTokenizer.normalize(header.facility) }.uniq.size > 1
      end

      def resolve_patient_tokens(obligations, adapter:, facility:)
        tokens = {}
        unresolved_patients = 0
        missing = 0
        obligations.each do |obligation|
          dfn = obligation.patient_dfn
          if blank_patient_number?(dfn)
            missing += 1
            next
          end
          key = Corvid::PatientTokenizer.normalize(dfn)
          unless tokens.key?(key)
            tokens[key] = Corvid::PatientTokenizer.resolve(adapter, facility: facility, local_id: key)
          end
          unresolved_patients += 1 if tokens[key].nil?
        end
        [ tokens, unresolved_patients, missing ]
      end

      def log_patient_token_signals(unresolved_patients, rows_missing_patient_number, source_file:)
        return unless unresolved_patients.positive? || rows_missing_patient_number.positive?

        Rails.logger.warn(
          "[PrcImporter] unresolved_patients=#{unresolved_patients} " \
          "rows_missing_patient_number=#{rows_missing_patient_number} source=#{source_file}"
        )
      end

      def patient_identifier_for(dfn, patient_tokens)
        return nil if blank_patient_number?(dfn)

        patient_tokens[Corvid::PatientTokenizer.normalize(dfn)]
      end

      # Bulk-upsert obligations in a single round trip. Callers pass the
      # last-record-wins list. Pre-queries existing ids so we can report
      # inserted vs updated (upsert_all returns no per-row outcomes).
      def upsert_obligations(obligations, tenant:, facility:, source_file:, imported_at:, patient_tokens:)
        return { inserted: 0, updated: 0 } if obligations.empty?

        unique_obligations = obligations
        ids = unique_obligations.map(&:obligation_id)
        existing_ids = Corvid::PrcObligation.where(obligation_id: ids).pluck(:obligation_id).to_set

        rows = unique_obligations.map do |o|
          {
            tenant_identifier: tenant,
            facility_identifier: facility,
            obligation_id: o.obligation_id,
            patient_identifier: patient_identifier_for(o.patient_dfn, patient_tokens),
            vendor_id: o.vendor_id,
            procedure_code: o.procedure_code,
            service_date: o.service_date,
            status: o.status,
            billed_amount_cents: to_cents(o.billed_amount),
            paid_amount_cents: to_cents(o.paid_amount),
            savings_cents: to_cents(o.savings),
            balance_cents: to_cents(o.balance),
            currency_iso: "USD",
            fiscal_year: o.fiscal_year,
            source_file: source_file,
            imported_at: imported_at
          }
        end

        Corvid::PrcObligation.upsert_all(
          rows,
          unique_by: :idx_corvid_prc_obligations_tenant_oblig
        )

        inserted = ids.count { |id| !existing_ids.include?(id) }
        { inserted: inserted, updated: ids.size - inserted }
      end

      # Reconcile payments per obligation, then bulk-upsert. Reconciliation
      # treats every obligation in this file as a complete restatement of
      # its payments — rows with payment_ids not in the file are deleted,
      # and obligations listed with zero payments have all their payments
      # dropped. Payments whose obligation isn't in this same file are
      # treated as orphans (parser drift / truncated upload signal),
      # dropped, counted, and logged.
      def reconcile_and_upsert_payments(payments, tenant:, oblig_pks_in_file:, source_file:)
        # Last-record-wins dedup (same rationale as obligations above).
        unique_payments = last_record_wins(payments, &:payment_id)

        rows = []
        dropped_orphan = 0
        payment_ids_by_oblig_pk = Hash.new { |h, k| h[k] = [] }

        unique_payments.each do |p|
          oblig_pk = oblig_pks_in_file[p.obligation_id]
          unless oblig_pk
            dropped_orphan += 1
            next
          end

          rows << {
            tenant_identifier: tenant,
            prc_obligation_id: oblig_pk,
            payment_id: p.payment_id,
            paid_date: p.paid_date,
            amount_cents: to_cents(p.amount),
            currency_iso: "USD",
            vendor_name: p.vendor_name
          }
          payment_ids_by_oblig_pk[oblig_pk] << p.payment_id
        end

        if dropped_orphan.positive?
          Rails.logger.warn(
            "[PrcImporter] dropped #{dropped_orphan} orphan payment(s) " \
            "(obligation not in same export) source=#{source_file}"
          )
        end

        oblig_pks_in_file.each_value do |oblig_pk|
          pmt_ids_in_file = payment_ids_by_oblig_pk[oblig_pk]
          scope = Corvid::PrcPayment.where(prc_obligation_id: oblig_pk)
          scope = scope.where.not(payment_id: pmt_ids_in_file) if pmt_ids_in_file.any?
          scope.delete_all
        end

        if rows.any?
          Corvid::PrcPayment.upsert_all(
            rows,
            unique_by: :idx_corvid_prc_payments_tenant_pmt
          )
        end

        { imported: rows.size, dropped_orphan: dropped_orphan }
      end

      # Convert a BigDecimal/Numeric/nil from the PRC parser into integer
      # subunit-cents for write to a `*_cents` column. PRC export files
      # are always USD-denominated (US IHS), so this assumes 100 cents per
      # dollar. International tenants don't go through this importer —
      # they have their own ingest paths that pass currency through.
      def to_cents(value)
        return nil if value.nil?
        (BigDecimal(value.to_s) * 100).to_i
      end

      def obligation_pks_for(obligation_external_ids)
        return {} if obligation_external_ids.empty?

        Corvid::PrcObligation
          .where(obligation_id: obligation_external_ids)
          .pluck(:obligation_id, :id)
          .to_h
      end

      # Analyzer expects an in-memory Report struct; reconstruct one for a
      # single persisted obligation so we can reuse the analyzer logic.
      def analyze_one(obligation)
        header = Corvid::PrcReportParser::Header.new(
          type: nil,
          facility: obligation.facility_identifier,
          export_date: obligation.imported_at&.to_date,
          version: nil
        )
        oblig_struct = Corvid::PrcReportParser::Obligation.new(
          obligation_id: obligation.obligation_id,
          patient_dfn: nil,
          patient_identifier: obligation.patient_identifier,
          vendor_id: obligation.vendor_id,
          procedure_code: obligation.procedure_code,
          service_date: obligation.service_date,
          status: obligation.status,
          billed_amount: obligation.billed_amount,
          paid_amount: obligation.paid_amount,
          savings: obligation.savings,
          balance: obligation.balance,
          fiscal_year: obligation.fiscal_year
        )

        Corvid::PrcOverpaymentAnalyzer.analyze_obligation(oblig_struct, header)
      end
    end
  end
end
