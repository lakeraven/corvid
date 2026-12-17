# frozen_string_literal: true

module Corvid
  # Analyzes a parsed RPMS PRC report and computes Medicare-Like Rate
  # overpayment per obligation under 42 CFR 136.30. Routes each obligation
  # to the appropriate CMS payment system based on its mapped billing code:
  # PFS for professional services, IPPS DRG for inpatient hospital, OPPS
  # APC for hospital outpatient.
  #
  # Per-payment-system data status:
  #   - PFS uses real ingested CMS data → :clear results.
  #   - IPPS routes through real CMS Final Rule data when loaded for the
  #     (year, DRG, locality) — :clear / :real. When the loaded row's
  #     release_label starts with "stub" (seed canonical CSVs from the
  #     release), or no row is loaded and the in-code IppsStubRateProvider
  #     fills in, results are :stub_estimate / :stub. See
  #     docs/cms_ipps_data.md for coverage status by FY and the
  #     production-ingest workflow.
  #   - OPPS routes through real CMS Final Rule data when loaded for
  #     the (calendar year, APC, locality) — :clear / :real. When the
  #     loaded row's release_label starts with "stub", or no row is
  #     loaded and the in-code OppsStubRateProvider fills in, results
  #     are :stub_estimate / :stub. OPPS uses calendar-year boundaries
  #     (Jan 1), unlike IPPS which uses federal fiscal year.
  #
  # **Screening estimate, not adjudication.** The IPPS pricing formula
  # (`weight × base_rate × wage_index`) is the standard operating
  # payment, intentionally without IME, DSH, capital, outlier, or
  # transfer adjustments. The OPPS formula
  # (`apc_weight × conversion_factor × wage_index`) similarly omits
  # status-indicator packaging, copay/coinsurance, outlier, and
  # device/drug pass-through adjustments. Both are recovery-triage
  # screening estimates — not claim-adjudication amounts. Demand-letter
  # dollar figures should cite the analyzer's source/confidence labels
  # alongside any total.
  #
  # Public contract notes for callers:
  #   - Result#recovery_confidence values: :clear, :stub_estimate,
  #     :unmapped_procedure, :unmapped_facility, :no_rate_for_year
  #   - Result#rate_source values: :real (PFS / IPPS / OPPS with real
  #     CMS data) or :stub (IPPS / OPPS fallback when real data isn't
  #     loaded for the year)
  #   - Result#wage_area, Result#wage_area_basis, and
  #     Result#facility_cbsa are set only when OPPS or ASC was priced
  #     by OppsRateProvider or AscRateProvider. PFS, IPPS, and in-code
  #     stub fallbacks leave them nil. The facility CBSA is resolved
  #     and recorded on facility_cbsa. Pricing stays at NATIONAL: that
  #     CBSA is not passed to the providers. Applying a CBSA wage index
  #     waits on a decision about the labor-related share. The
  #     providers currently multiply the whole payment by the wage
  #     index. IPPS stays on the NATIONAL wage row.
  #     wage_area is the locality the provider applied.
  #     :national_cbsa_not_applied — applied NATIONAL, and a CBSA resolved.
  #     :national_no_cbsa — applied NATIONAL, ZIP well formed, no
  #     crosswalk row for that fiscal year.
  #     :national_no_zip — applied NATIONAL, ZIP nil, blank, or malformed.
  #     :no_wage_index — no wage row was loaded, so wage index 1.0 was
  #     applied and wage_area is nil. When a CBSA resolved, the note
  #     records it as resolved and not applied.
  #     Any other applied locality raises UnexpectedWageArea. That path
  #     is unreachable while lookups are NATIONAL and is the fail-closed
  #     guard. The same fact is appended to notes, which reanalyze
  #     persists. recovery_confidence and rate_source are unchanged.
  #   - Summary exposes total_overpayment_known (sum where confidence is
  #     :clear) and total_overpayment_stub_estimate (sum where confidence
  #     is :stub_estimate). total_medicare_equivalent intentionally
  #     sums only :clear results — the stub-derived equivalent dollars
  #     belong to a different statistical population and shouldn't mix
  #     into a single "Medicare-equivalent" figure on a report.
  module PrcOverpaymentAnalyzer
    # Per-obligation result. rate_source_release carries the
    # release_label of the underlying rate row (PFS FeeScheduleEntry,
    # IppsDrgWeight/IppsHospitalRate, OppsApcWeight/OppsConversionFactor)
    # so PrcImporter.reanalyze can persist provenance and the audit
    # packet's methodology.json can attribute each recoverable dollar
    # to a specific CMS release. Nil for in-code stub fallback or
    # exception paths (no source release to attribute).
    #
    # wage_area, wage_area_basis, and facility_cbsa follow the module
    # contract above. They are set for OPPS and ASC results from the
    # real providers and stay nil on every other path. facility_cbsa
    # is the resolved CBSA or nil. wage_area is the locality applied.
    Result = Struct.new(
      :obligation_id, :patient_dfn, :vendor_id,
      :procedure_code, :hcpcs, :drg, :apc, :procedure_description,
      :service_date, :facility_zip, :locality,
      :billed_amount, :paid_amount,
      :medicare_equivalent, :overpayment,
      :payment_system, :rate_source, :recovery_confidence,
      :rate_source_release,
      :notes,
      :wage_area, :wage_area_basis, :facility_cbsa,
      keyword_init: true
    )

    # Aggregate roll-up returned by `analyze`.
    Summary = Struct.new(
      :obligations_analyzed,
      :total_billed, :total_paid,
      :total_medicare_equivalent, :total_overpayment_known,
      :total_overpayment_stub_estimate,
      :by_confidence,
      :results,
      keyword_init: true
    )

    # OPPS/ASC applied a wage-row locality other than NATIONAL. Nil (no
    # row loaded) is classified, not raised. Raising fails closed.
    # Unreachable while the analyzer asks the providers for NATIONAL.
    class UnexpectedWageArea < StandardError; end

    # Recovery confidence levels.
    #   :clear                  — Medicare equivalent from real CMS data; overpayment is final
    #   :stub_estimate          — Hospital obligation priced via stub provider; rough but actionable
    #   :unmapped_procedure     — Procedure description not in PrcProcedureDictionary
    #   :unmapped_facility      — RPMS facility code not in PrcFacilityDictionary
    #   :no_rate_for_year       — DB has no PFS row for this CPT/locality on the service date
    #   :missing_service_date   — Obligation has no parseable service_date (malformed
    #                             YYYYMMDD upstream); ops must clean the obligation itself,
    #                             distinct from a fee-schedule gap.

    class << self
      def analyze(report)
        results = report.obligations.map { |o| analyze_obligation(o, report.header) }
        summarize(results)
      end

      def analyze_obligation(obligation, header)
        # Short-circuit before procedure/facility lookup: without a
        # service_date, none of the downstream rate paths can do
        # anything sensible. Route this to its own ops-triage reason
        # rather than letting it fall through to :no_rate_for_year,
        # which would mislead ops into looking for missing rate data.
        return missing_service_date(obligation) if obligation.service_date.nil?

        proc_info = Corvid::PrcProcedureDictionary.lookup(obligation.procedure_code)
        facility = Corvid::PrcFacilityDictionary.lookup(header.facility)

        return unmapped_procedure(obligation, facility) unless proc_info
        return unmapped_facility(obligation, proc_info) unless facility

        result = if proc_info.drg
          analyze_inpatient(obligation, proc_info, facility)
        elsif proc_info.apc
          analyze_outpatient(obligation, proc_info, facility)
        else
          analyze_professional(obligation, proc_info, facility)
        end

        apply_cah_adjustment(result)
      end

      private

      # Critical Access Hospitals are paid by Medicare at 101% of reasonable
      # cost. Apply the same 1.01× ceiling at the analyzer boundary when the
      # obligation's vendor is on the CAH registry and the CAH designation
      # was in effect on the service date. The underlying rate row's
      # release_label is preserved so audit-packet provenance is unchanged.
      # Called from analyze_obligation so both the batch path
      # (PrcOverpaymentAnalyzer.analyze) and the per-row importer path
      # (PrcImporter.reanalyze → analyze_obligation) get the adjustment.
      def apply_cah_adjustment(result)
        return result if result.medicare_equivalent.nil?
        return result unless Corvid::CahFacility.applies?(
          vendor_id: result.vendor_id, on: result.service_date
        )

        adjusted = (BigDecimal(result.medicare_equivalent.to_s) * BigDecimal("1.01")).round(2).to_f
        paid = result.paid_amount.to_f
        result.medicare_equivalent = adjusted
        result.overpayment = [ paid - adjusted, 0 ].max.round(2)
        existing = result.notes.to_s
        suffix = " [CAH 1.01× multiplier applied]"
        result.notes = existing.empty? ? suffix.strip : "#{existing}#{suffix}"
        result
      end

      def analyze_professional(obligation, proc_info, facility)
        entry = professional_entry(proc_info.hcpcs, facility.locality, obligation.service_date)

        if entry.nil?
          return Result.new(
            base_fields(obligation, proc_info, facility).merge(
              payment_system: :pfs,
              rate_source: nil, # no rate looked up successfully
              recovery_confidence: :no_rate_for_year,
              notes: "No PFS rate found for CPT #{proc_info.hcpcs} in locality " \
                     "#{facility.locality} on #{obligation.service_date}"
            )
          )
        end

        rate = entry.medicare_rate.to_f.round(2)
        Result.new(
          base_fields(obligation, proc_info, facility).merge(
            medicare_equivalent: rate,
            overpayment: [ obligation.paid_amount.to_f - rate, 0 ].max.round(2),
            payment_system: :pfs,
            rate_source: :real,
            recovery_confidence: :clear,
            # .presence collapses "" → nil so a blank label doesn't leak
            # into methodology.json's rate_source_releases list.
            rate_source_release: entry.release_label.presence
          )
        )
      end

      def analyze_inpatient(obligation, proc_info, facility)
        # IPPS lookup (#276): real CMS data first; fall back to in-code
        # stub provider when no row is loaded. Recovery confidence keys
        # off the loaded row's release_label — "stub_v1" (or any "stub_*"
        # prefix) marks :stub_estimate so seed canonical CSVs we ship
        # in the release don't get misrepresented as recoverable-now.
        # Real CMS Final Rule labels (e.g., "cms_fy2026_final_rule")
        # mark :clear / :real.
        lookup = Corvid::IppsRateProvider.lookup_for(
          drg_code: proc_info.drg,
          locality: wage_area(facility),
          date: obligation.service_date
        )

        if lookup
          stub_derived = lookup.release_label.to_s.start_with?("stub")
          Result.new(
            base_fields(obligation, proc_info, facility).merge(
              medicare_equivalent: lookup.rate,
              overpayment: [ obligation.paid_amount.to_f - lookup.rate, 0 ].max.round(2),
              payment_system: :ipps,
              rate_source: stub_derived ? :stub : :real,
              recovery_confidence: stub_derived ? :stub_estimate : :clear,
              rate_source_release: lookup.release_label.presence,
              notes: stub_derived ?
                "Inpatient hospital claim (DRG #{proc_info.drg}). Priced via " \
                "stub-derived IPPS canonical CSV (release=#{lookup.release_label}); " \
                "replace with real CMS Final Rule data as it's normalized." :
                "Inpatient hospital claim (DRG #{proc_info.drg}). " \
                "Priced via real CMS IPPS Final Rule (release=#{lookup.release_label})."
            )
          )
        else
          stub_rate = Corvid::IppsStubRateProvider.rate_for(
            drg_code: proc_info.drg,
            locality: facility.locality,
            date: obligation.service_date
          )
          Result.new(
            base_fields(obligation, proc_info, facility).merge(
              medicare_equivalent: stub_rate,
              overpayment: stub_rate ? [ obligation.paid_amount.to_f - stub_rate, 0 ].max.round(2) : nil,
              payment_system: :ipps,
              rate_source: stub_rate ? :stub : nil,
              recovery_confidence: stub_rate ? :stub_estimate : :no_rate_for_year,
              notes: "Inpatient hospital claim (DRG #{proc_info.drg}). Real IPPS " \
                     "rate unavailable for this (year, DRG, locality); using stub " \
                     "national-average estimate."
            )
          )
        end
      end

      # Look up the Medicare professional-component rate for a CPT code,
      # locality, and service date directly via FeeScheduleEntry. Bypasses
      # a ZIP-to-locality step because the PRC dictionary
      # already gives us the locality.
      def professional_entry(cpt_code, locality, service_date)
        return nil if cpt_code.nil? || locality.nil? || service_date.nil?

        Corvid::FeeScheduleEntry.rate_for(
          cpt_code: cpt_code,
          locality: locality,
          date: service_date
        )
      end

      def analyze_outpatient(obligation, proc_info, facility)
        # OPPS lookup (#277): real CMS data first; fall back to in-code
        # stub provider when no row is loaded. Mirrors the IPPS analyze_
        # inpatient pattern — release_label drives confidence label.
        #
        # ASC routing (#278): when the obligation's vendor is in the
        # corvid_asc_facilities registry on the service date, route to
        # AscRateProvider. ASC publishes rates per HCPCS (not per APC),
        # so we pass proc_info.hcpcs — different lookup key than OPPS.
        # If the ASC lookup misses (procedure isn't ASC-covered, or
        # our Addendum AA data isn't loaded for that year), fall
        # through to the OPPS path as a conservative default rather
        # than dropping straight to the stub provider.
        #
        # Conversion-factor periods (#352): when CF rows exist for the
        # year but no single effective period covers the service date
        # (a gap or an overlap), the provider returns an unpriced
        # lookup. That is "could not price": no stub, and an ASC claim
        # does not fall through to OPPS.
        #
        # Wage area (#372): resolve the facility CBSA once and record
        # it. Pass wage_area (nil), which both providers normalize to
        # NATIONAL. The CBSA must not reach the providers. Applying a
        # CBSA wage index waits on the labor-related share: the
        # providers multiply the whole payment by the wage index.
        cbsa = Corvid::PrcFacilityDictionary.cbsa_for(
          zip: facility.zip, on: obligation.service_date
        )
        is_asc = Corvid::AscFacility.applies?(
          vendor_id: obligation.vendor_id, on: obligation.service_date
        )
        asc_lookup = is_asc ? Corvid::AscRateProvider.lookup_for(
          hcpcs_code: proc_info.hcpcs,
          locality: wage_area(facility),
          date: obligation.service_date
        ) : nil

        if asc_lookup&.unpriced_reason
          return cf_period_unresolved(obligation, proc_info, facility, payment_system: :asc)
        end

        if asc_lookup
          stub_derived = asc_lookup.release_label.to_s.start_with?("stub")
          notes = stub_derived ?
            "Ambulatory surgical center (HCPCS #{proc_info.hcpcs}). Priced via " \
            "stub-derived ASC canonical CSV (release=#{asc_lookup.release_label})." :
            "Ambulatory surgical center (HCPCS #{proc_info.hcpcs}). " \
            "Priced via real CMS ASC Final Rule (release=#{asc_lookup.release_label})."
          return Result.new(
            base_fields(obligation, proc_info, facility).merge(
              medicare_equivalent: asc_lookup.rate,
              overpayment: [ obligation.paid_amount.to_f - asc_lookup.rate, 0 ].max.round(2),
              payment_system: :asc,
              rate_source: stub_derived ? :stub : :real,
              recovery_confidence: stub_derived ? :stub_estimate : :clear,
              rate_source_release: asc_lookup.release_label.presence
            ).merge(outpatient_wage_area(
              notes, cbsa: cbsa, lookup: asc_lookup, facility: facility,
              service_date: obligation.service_date
            ))
          )
        end

        lookup = Corvid::OppsRateProvider.lookup_for(
          apc_code: proc_info.apc,
          locality: wage_area(facility),
          date: obligation.service_date
        )

        if lookup&.unpriced_reason
          return cf_period_unresolved(obligation, proc_info, facility, payment_system: :opps)
        end

        if lookup
          stub_derived = lookup.release_label.to_s.start_with?("stub")
          notes = stub_derived ?
            "Hospital outpatient (APC #{proc_info.apc}). Priced via " \
            "stub-derived OPPS canonical CSV (release=#{lookup.release_label})." :
            "Hospital outpatient (APC #{proc_info.apc}). " \
            "Priced via real CMS OPPS Final Rule (release=#{lookup.release_label})."
          Result.new(
            base_fields(obligation, proc_info, facility).merge(
              medicare_equivalent: lookup.rate,
              overpayment: [ obligation.paid_amount.to_f - lookup.rate, 0 ].max.round(2),
              payment_system: :opps,
              rate_source: stub_derived ? :stub : :real,
              recovery_confidence: stub_derived ? :stub_estimate : :clear,
              rate_source_release: lookup.release_label.presence
            ).merge(outpatient_wage_area(
              notes, cbsa: cbsa, lookup: lookup, facility: facility,
              service_date: obligation.service_date
            ))
          )
        else
          stub_rate = Corvid::OppsStubRateProvider.rate_for(
            apc_code: proc_info.apc,
            locality: facility.locality,
            date: obligation.service_date
          )
          Result.new(
            base_fields(obligation, proc_info, facility).merge(
              medicare_equivalent: stub_rate,
              overpayment: stub_rate ? [ obligation.paid_amount.to_f - stub_rate, 0 ].max.round(2) : nil,
              payment_system: :opps,
              rate_source: stub_rate ? :stub : nil,
              recovery_confidence: stub_rate ? :stub_estimate : :no_rate_for_year,
              notes: "Hospital outpatient (APC #{proc_info.apc}). Real OPPS " \
                     "rate unavailable for this (year, APC, locality); using " \
                     "stub national-average estimate."
            )
          )
        end
      end

      # An outpatient claim whose service date no single conversion-
      # factor period covers (#352). Rows exist for the year, so this is
      # "could not determine", not "not loaded"; nothing is priced.
      def cf_period_unresolved(obligation, proc_info, facility, payment_system:)
        label = payment_system == :asc ?
          "Ambulatory surgical center (HCPCS #{proc_info.hcpcs})" :
          "Hospital outpatient (APC #{proc_info.apc})"
        Result.new(
          base_fields(obligation, proc_info, facility).merge(
            medicare_equivalent: nil,
            overpayment: nil,
            payment_system: payment_system,
            rate_source: nil,
            recovery_confidence: :no_rate_for_year,
            notes: "#{label}. #{payment_system.to_s.upcase} conversion factor could not be " \
                   "determined for #{obligation.service_date.iso8601}: the effective periods " \
                   "loaded for CY #{obligation.service_date.year} leave that date uncovered or " \
                   "cover it more than once. Not priced."
          )
        )
      end

      def unmapped_procedure(obligation, facility)
        Result.new(
          obligation_id: obligation.obligation_id,
          patient_dfn: obligation.patient_dfn,
          vendor_id: obligation.vendor_id,
          procedure_code: obligation.procedure_code,
          service_date: obligation.service_date,
          facility_zip: facility&.zip,
          locality: facility&.locality,
          billed_amount: obligation.billed_amount.to_f,
          paid_amount: obligation.paid_amount.to_f,
          recovery_confidence: :unmapped_procedure,
          notes: "Procedure code '#{obligation.procedure_code}' not in PrcProcedureDictionary. " \
                 "Register a mapping to enable repricing."
        )
      end

      def unmapped_facility(obligation, proc_info)
        Result.new(
          obligation_id: obligation.obligation_id,
          patient_dfn: obligation.patient_dfn,
          vendor_id: obligation.vendor_id,
          procedure_code: obligation.procedure_code,
          hcpcs: proc_info.hcpcs,
          procedure_description: proc_info.description,
          service_date: obligation.service_date,
          billed_amount: obligation.billed_amount.to_f,
          paid_amount: obligation.paid_amount.to_f,
          recovery_confidence: :unmapped_facility,
          notes: "Facility code not in PrcFacilityDictionary; cannot determine locality."
        )
      end

      def missing_service_date(obligation)
        Result.new(
          obligation_id: obligation.obligation_id,
          patient_dfn: obligation.patient_dfn,
          vendor_id: obligation.vendor_id,
          procedure_code: obligation.procedure_code,
          service_date: nil,
          billed_amount: obligation.billed_amount.to_f,
          paid_amount: obligation.paid_amount.to_f,
          recovery_confidence: :missing_service_date,
          notes: "Obligation has no parseable service_date (upstream date malformed); " \
                 "cannot select a fee schedule. Clean the obligation row, then re-import."
        )
      end

      # Nil normalizes to NATIONAL inside the IPPS, OPPS, and ASC
      # providers. All three price on that row. PFS locality codes
      # overlap wage-area codes (PFS "02" Seattle vs. wage area "02"
      # rural Alaska), so this never returns the dictionary locality.
      # OPPS and ASC resolve the facility CBSA and record it; they pass
      # this nil, not the CBSA (#372). Applying a CBSA wage index waits
      # on the labor-related share. Those providers multiply the whole
      # payment by the wage index.
      def wage_area(_facility)
        nil
      end

      # Fields for an OPPS or ASC result priced by the real provider.
      # wage_area is the locality the provider applied. facility_cbsa
      # is the resolved CBSA, which was not passed to the provider.
      def outpatient_wage_area(notes, cbsa:, lookup:, facility:, service_date:)
        classified = classify_outpatient_wage_area(
          cbsa: cbsa, applied: lookup.wage_area, zip: facility.zip, service_date: service_date
        )
        {
          wage_area: lookup.wage_area,
          wage_area_basis: classified[:wage_area_basis],
          facility_cbsa: cbsa,
          notes: append_wage_area_note(notes, classified[:note])
        }
      end

      # Classify the wage row the provider applied. Lookups are asked
      # for NATIONAL, so any other locality is a defect.
      def classify_outpatient_wage_area(cbsa:, applied:, zip:, service_date:)
        fy = federal_fiscal_year(service_date)
        return no_wage_index_classification(cbsa, fy) if applied.nil?

        national = IppsHospitalRate::NATIONAL_LOCALITY
        return national_cbsa_not_applied_classification(zip, cbsa, fy) if applied == national && cbsa
        return national_no_cbsa_classification(zip, fy) if applied == national && well_formed_facility_zip?(zip)
        return national_no_zip_classification if applied == national

        raise UnexpectedWageArea, unexpected_wage_area_message(applied, cbsa, national, fy)
      end

      def no_wage_index_classification(cbsa, fy)
        resolved = cbsa ? " (facility CBSA #{cbsa} resolved, not applied)" : ""
        {
          wage_area_basis: :no_wage_index,
          note: "[wage area: none - no wage index loaded for FY #{fy}; wage index 1.0 applied#{resolved}]"
        }
      end

      def national_cbsa_not_applied_classification(zip, cbsa, fy)
        {
          wage_area_basis: :national_cbsa_not_applied,
          note: "[wage area: NATIONAL - facility ZIP #{zip} resolves to CBSA #{cbsa} for FY #{fy}; " \
                "CBSA wage index not applied pending the OPPS/ASC labor-share decision]"
        }
      end

      def national_no_cbsa_classification(zip, fy)
        {
          wage_area_basis: :national_no_cbsa,
          note: "[wage area: NATIONAL fallback - facility ZIP #{zip} has no CBSA crosswalk row for FY #{fy}]"
        }
      end

      def national_no_zip_classification
        {
          wage_area_basis: :national_no_zip,
          note: "[wage area: NATIONAL fallback - facility ZIP missing or malformed; CBSA not resolvable]"
        }
      end

      def well_formed_facility_zip?(zip)
        Corvid::PrcFacilityDictionary.well_formed_zip?(zip)
      end

      def unexpected_wage_area_message(applied, cbsa, national, fy)
        "wage row locality #{applied.inspect} is not #{national} " \
          "(facility CBSA #{cbsa.inspect}) for FY #{fy}"
      end

      # FY starts October 1, the same year cbsa_for and the IPPS wage
      # index use.
      def federal_fiscal_year(date)
        date.month >= 10 ? date.year + 1 : date.year
      end

      def append_wage_area_note(notes, note)
        existing = notes.to_s
        return note if existing.empty?

        "#{existing} #{note}"
      end

      def base_fields(obligation, proc_info, facility)
        {
          obligation_id: obligation.obligation_id,
          patient_dfn: obligation.patient_dfn,
          vendor_id: obligation.vendor_id,
          procedure_code: obligation.procedure_code,
          hcpcs: proc_info.hcpcs,
          drg: proc_info.drg,
          apc: proc_info.apc,
          procedure_description: proc_info.description,
          service_date: obligation.service_date,
          facility_zip: facility.zip,
          locality: facility.locality,
          billed_amount: obligation.billed_amount.to_f,
          paid_amount: obligation.paid_amount.to_f
        }
      end

      def summarize(results)
        by_confidence = results.group_by(&:recovery_confidence).transform_values(&:size)
        clear = results.select { |r| r.recovery_confidence == :clear }
        stub = results.select { |r| r.recovery_confidence == :stub_estimate }

        Summary.new(
          obligations_analyzed: results.size,
          total_billed: sum(results, :billed_amount),
          total_paid: sum(results, :paid_amount),
          total_medicare_equivalent: sum(clear, :medicare_equivalent),
          total_overpayment_known: sum(clear, :overpayment),
          total_overpayment_stub_estimate: sum(stub, :overpayment),
          by_confidence: by_confidence,
          results: results
        )
      end

      def sum(results, attr)
        results.sum { |r| r.send(attr).to_f }.round(2)
      end
    end
  end
end
