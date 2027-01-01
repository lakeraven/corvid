# frozen_string_literal: true

require "bigdecimal"
require "csv"
require "json"
require "corvid/claims/check"

module Corvid
  module Claims
    class Replay
      CSV_HEADERS = %w[
        replay obligation_id currency paid paid_unavailable_reason allowed
        allowed_unavailable_reason difference rate_source recovery_confidence
        rate_source_release
      ].freeze
      MONEY_KEYS = %i[paid allowed difference].freeze
      FORMULA_PREFIX = /\A[=+\-@\t\r]/
      CONFIDENCE_REASON = {
        "unmapped_procedure" => "unmapped procedure",
        "unmapped_facility" => "unmapped facility",
        "no_rate_for_year" => "no rate for year",
        "missing_service_date" => "missing service date",
        "stub_estimate" => "pricing not adjudication-grade"
      }.freeze

      class Report
        attr_reader :rows, :summary

        def initialize(tenant:, filters:, rows:, summary:, check_names:)
          @tenant = tenant
          @filters = filters
          @rows = rows
          @summary = summary
          @check_names = check_names.map(&:to_s)
          @generated_at = Time.current.iso8601
        end

        def to_csv
          headers = CSV_HEADERS + @check_names.map { |name| "check_#{name}" }
          CSV.generate do |csv|
            csv << headers
            rows.each { |row| csv << headers.map { |h| csv_value(row, h) } }
          end
        end

        def to_json(*_args)
          JSON.generate(
            "replay" => true, "tenant" => @tenant, "generated_at" => @generated_at,
            "filters" => stringify(@filters), "summary" => stringify(@summary),
            "claims" => rows.map { |row| stringify(row) }
          )
        end

        private

        def csv_value(row, header)
          return csv_check(row[:checks][header.delete_prefix("check_")]) if header.start_with?("check_")

          text = row[header.to_sym].nil? ? "" : row[header.to_sym].to_s
          return text if MONEY_KEYS.include?(header.to_sym) || header == "replay"

          text.match?(FORMULA_PREFIX) ? "'#{text}" : text
        end

        def csv_check(check)
          return "" if check.nil?
          return "pass" if check[:status] == "pass"
          return "hold: #{check[:reason]}" if check[:status] == "hold"

          "could not determine: #{check[:missing]}"
        end

        def stringify(value)
          case value
          when Hash then value.each_with_object({}) { |(k, v), out| out[k.to_s] = stringify(v) }
          when Array then value.map { |item| stringify(item) }
          else value
          end
        end
      end

      def self.run(tenant:, fiscal_year: nil, from: nil, to: nil)
        raise ArgumentError, "tenant is blank" if tenant.nil? || tenant.to_s.strip.empty?

        from_date, to_date = window(fiscal_year, from, to)
        filters = fiscal_year ? { fiscal_year: Integer(fiscal_year) } : { from: from_date.iso8601, to: to_date.iso8601 }
        TenantContext.with_tenant(tenant) { new(from_date, to_date).build(tenant, filters) }
      end

      def self.window(fiscal_year, from, to)
        raise ArgumentError, "pass fiscal_year or from/to, not both" if fiscal_year && (from || to)
        return [ Date.new(Integer(fiscal_year) - 1, 10, 1), Date.new(Integer(fiscal_year), 9, 30) ] if fiscal_year
        raise ArgumentError, "from and to are both required" unless from && to

        from_d = from.to_date
        to_d = to.to_date
        raise ArgumentError, "from must be on or before to" if from_d > to_d

        [ from_d, to_d ]
      end

      def initialize(from_date, to_date)
        @from_date = from_date
        @to_date = to_date
      end

      def build(tenant, filters)
        checks = Check.registered.dup
        missing_dates = PrcObligation.where(service_date: nil).count
        obligations = PrcObligation.includes(:prc_payments).where(service_date: @from_date..@to_date).order(:obligation_id)
        built = obligations.map { |obligation| replay_row(obligation, checks) }
        Report.new(
          tenant: tenant, filters: filters, rows: built.map { |item| item[:row] },
          summary: summarize(built, missing_dates), check_names: checks.map { |check| check.name.to_s }
        )
      end

      private

      def replay_row(obligation, checks)
        paid_cents, paid_reason = paid_amount(obligation)
        allowed_cents, allowed_reason, result = allowed_amount(obligation)
        difference_cents = paid_cents && allowed_cents ? paid_cents - allowed_cents : nil
        currency = obligation.currency_iso
        context = { obligation: obligation, paid_cents: paid_cents, allowed_cents: allowed_cents,
                    paid_unavailable_reason: paid_reason, allowed_unavailable_reason: allowed_reason }
        row = {
          replay: true, obligation_id: obligation.obligation_id, currency: currency,
          paid: money_string(paid_cents, currency), paid_unavailable_reason: paid_reason,
          allowed: money_string(allowed_cents, currency), allowed_unavailable_reason: allowed_reason,
          difference: money_string(difference_cents, currency),
          rate_source: result&.rate_source&.to_s, recovery_confidence: result&.recovery_confidence&.to_s,
          rate_source_release: result&.rate_source_release, checks: run_checks(context, checks)
        }
        { row: row, paid_cents: paid_cents, allowed_cents: allowed_cents, difference_cents: difference_cents }
      end

      def paid_amount(obligation)
        payments = obligation.prc_payments.to_a
        return [ nil, "no payment records" ] if payments.empty?
        return [ nil, "payment amount missing" ] if payments.any? { |payment| payment.amount_cents.nil? }
        return [ nil, "payment currency mismatch" ] if payments.any? { |payment| payment.currency_iso != obligation.currency_iso }

        sum = payments.sum(&:amount_cents)
        obligated = obligation.paid_amount_cents
        if !obligated.nil? && sum != obligated
          return [ nil, "payment records disagree with obligation paid amount" ]
        end

        return [ nil, "paid amount not positive" ] unless sum.positive?

        [ sum, nil ]
      end

      def allowed_amount(obligation)
        result = analyze(obligation)
        return [ nil, "could not determine", nil ] if result.nil?

        reason = allowed_reason(obligation, result)
        return [ nil, reason, result ] if reason
        return [ nil, "currency not priced", result ] unless obligation.currency_iso.to_s == "USD"

        cents = usd_minor_units(result.medicare_equivalent)
        return [ nil, "could not determine", result ] if cents.nil?
        return [ nil, "no positive rate", result ] unless cents.positive?

        reason = cah_unavailable_reason(obligation)
        reason ? [ nil, reason, result ] : [ cents, nil, result ]
      end

      def analyze(obligation)
        header = PrcReportParser::Header.new(facility: obligation.facility_identifier, export_date: obligation.imported_at&.to_date)
        struct = PrcReportParser::Obligation.new(
          obligation_id: obligation.obligation_id, patient_dfn: obligation.patient_dfn,
          vendor_id: obligation.vendor_id, procedure_code: obligation.procedure_code,
          service_date: obligation.service_date, billed_amount: obligation.billed_amount,
          paid_amount: obligation.paid_amount, fiscal_year: obligation.fiscal_year
        )
        PrcOverpaymentAnalyzer.analyze_obligation(struct, header)
      rescue StandardError => error
        Rails.logger.warn("[Corvid::Claims::Replay] #{error.class} obligation #{obligation.id}")
        nil
      end

      def allowed_reason(obligation, result)
        mapped = CONFIDENCE_REASON[result.recovery_confidence.to_s]
        return mapped if mapped
        return "could not determine" unless result.recovery_confidence.to_s == "clear"
        return "currency not priced" unless obligation.currency_iso.to_s == "USD"
        return "pricing not adjudication-grade" unless pfs_adjudication_grade?(result)
        return "no cited release" if result.rate_source_release.to_s.strip.empty?
        return "no rate for year" if pfs_prior_year?(obligation, result)

        nil
      end

      def pfs_adjudication_grade?(result)
        # The analyzer documents its hospital formulas as screening estimates priced on the NATIONAL wage row.
        return false unless result.payment_system.to_s == "pfs"
        return false unless result.rate_source.to_s == "real"

        !result.rate_source_release.to_s.downcase.start_with?("stub")
      end

      def cah_unavailable_reason(obligation)
        vendor_id = obligation.vendor_id.to_s.strip
        return "CAH status unknown" if vendor_id.empty? || !cah_registry_present?
        return "pricing not adjudication-grade" if CahFacility.applies?(vendor_id: vendor_id, on: obligation.service_date)
        return "CAH status unknown" if vendor_id.match?(/\A\d{10}\z/) &&
          Corvid::NpiCcnCrosswalk.ccns_for(npi: vendor_id, on: obligation.service_date).empty?

        nil
      end

      def cah_registry_present?
        return @cah_registry_present if defined?(@cah_registry_present)

        @cah_registry_present = CahFacility.exists?
      end

      def pfs_prior_year?(obligation, result)
        return false unless result.payment_system.to_s == "pfs"

        proc_info = PrcProcedureDictionary.lookup(obligation.procedure_code)
        facility = PrcFacilityDictionary.lookup(obligation.facility_identifier)
        return true unless proc_info && facility

        entry = FeeScheduleEntry.rate_for(cpt_code: proc_info.hcpcs, locality: facility.locality, date: obligation.service_date)
        entry.nil? || entry.effective_date.year < obligation.service_date.year
      end

      def run_checks(context, checks)
        checks.each_with_object({}) { |check, out| out[check.name.to_s] = encode_check(invoke_check(check, context)) }
      end

      def invoke_check(check, context)
        result = check.call(context)
        result.is_a?(CheckResult) ? result : CheckResult.could_not_determine("check did not return a result")
      rescue StandardError
        CheckResult.could_not_determine("check failed")
      end

      def encode_check(result)
        { status: result.status.to_s, reason: result.reason_code, missing: result.missing }
      end

      def summarize(built, missing_dates)
        {
          replay: true, claims_replayed: built.size,
          claims_with_difference: built.count { |item| item[:difference_cents] && !item[:difference_cents].zero? },
          total_paid: currency_totals(built, :paid_cents),
          paid_unknown: built.count { |item| item[:paid_cents].nil? },
          total_allowed: currency_totals(built, :allowed_cents),
          not_priced: built.count { |item| item[:allowed_cents].nil? },
          not_replayed_missing_service_date: missing_dates
        }
      end

      def currency_totals(built, cents_key)
        built.select { |item| item[cents_key] }.group_by { |item| item[:row][:currency] }.transform_values do |group|
          money_string(group.sum { |item| item[cents_key] }, group.first[:row][:currency])
        end
      end

      def money_string(minor_units, currency_iso)
        return nil if minor_units.nil?

        money = Money.new(minor_units, currency_iso)
        places = money.currency.exponent
        # BigDecimal#round(0) returns Integer here; to_s("F") needs a decimal.
        text = BigDecimal(money.amount.round(places).to_s).to_s("F")
        int, frac = text.split(".")
        frac = (frac || "").ljust(places, "0")[0, places]
        places.zero? ? int.to_s : "#{int}.#{frac}"
      end

      def usd_minor_units(amount)
        amount.nil? ? nil : (BigDecimal(amount.to_s) * 100).round(0).to_i
      end
    end
  end
end
