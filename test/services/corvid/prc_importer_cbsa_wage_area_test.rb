# frozen_string_literal: true

require "test_helper"

class Corvid::PrcImporterCbsaWageAreaTest < ActiveSupport::TestCase
  TENANT = "tnt_cbsa_persist"
  SERVICE_DATE = Date.new(2009, 5, 4)

  def setup
    Corvid::PrcProcedureDictionary.register(
      "OUTPATIENT_CBSA_PERSIST",
      hcpcs: "12345", apc: "5071",
      description: "Synthetic outpatient for CBSA persistence test"
    )
    Corvid::PrcFacilityDictionary.register(
      "RTF",
      name: "Rural tribal facility",
      city: "Synthetic City",
      state: "TS",
      zip: "88101",
      locality: "99"
    )
    Corvid::OppsApcWeight.create!(
      calendar_year: 2009, apc_code: "5071", relative_weight: BigDecimal("25.4378")
    )
    Corvid::OppsConversionFactor.create!(
      calendar_year: 2009, locality: "NATIONAL", conversion_factor: BigDecimal("70.0")
    )
    Corvid::IppsHospitalRate.create!(
      fiscal_year: 2009, locality: "NATIONAL",
      base_rate: 6_000.0, wage_index: BigDecimal("1.0")
    )
    Corvid::IppsHospitalRate.create!(
      fiscal_year: 2009, locality: "13740",
      base_rate: 6_000.0, wage_index: BigDecimal("0.8961")
    )
  end

  def teardown
    Corvid::PrcProcedureDictionary.reset!
    Corvid::PrcFacilityDictionary.reset!
    Corvid::ZipCbsaCrosswalk.unscoped.delete_all if Corvid.const_defined?(:ZipCbsaCrosswalk, false)
  end

  test "reanalyze persists NATIONAL medicare_equivalent and records resolved CBSA not applied" do
    Corvid::ZipCbsaCrosswalk.create!(
      fiscal_year: 2009, zip: "88101", cbsa: "13740", release_label: "spec_synthetic"
    )
    export = outpatient_prc(facility: "RTF", obligation_id: "OBL-CBSA-PERSIST")

    with_tenant(TENANT) do
      Corvid::PrcImporter.import(export, source_file: "rtf_opps.prc")
      Corvid::PrcImporter.reanalyze(tenant: TENANT)

      analysis = Corvid::PrcObligation.find_by!(obligation_id: "OBL-CBSA-PERSIST").latest_analysis
      assert_equal BigDecimal("1780.65"), analysis.medicare_equivalent.to_d
      assert_match(/CBSA 13740/, analysis.notes)
      assert_match(/not applied/, analysis.notes)
      refute_match(/wage area: CBSA 13740/, analysis.notes)
    end
  end

  test "reanalyze persists NATIONAL fallback in notes when ZIP has no crosswalk row" do
    export = outpatient_prc(facility: "SEA", obligation_id: "OBL-NATIONAL-PERSIST")

    with_tenant(TENANT) do
      Corvid::PrcImporter.import(export, source_file: "sea_opps.prc")
      Corvid::PrcImporter.reanalyze(tenant: TENANT)

      analysis = Corvid::PrcObligation.find_by!(obligation_id: "OBL-NATIONAL-PERSIST").latest_analysis
      assert_equal BigDecimal("1780.65"), analysis.medicare_equivalent.to_d
      assert_match(/NATIONAL fallback/, analysis.notes)
      assert_match(/no CBSA crosswalk row/, analysis.notes)
    end
  end

  private

  def outpatient_prc(facility:, obligation_id:)
    <<~PRC
      H^PRC_EXPORT^#{facility}^#{SERVICE_DATE.strftime("%Y%m%d")}^1
      O^#{obligation_id}^DFN001^VEND-HOSP^OUTPATIENT_CBSA_PERSIST^#{SERVICE_DATE.strftime("%Y%m%d")}^A^5000.00^3000.00^2000.00^0.00^2009
      P^#{obligation_id}^PMT-#{obligation_id}^20090630^CHK-CBSA^3000.00^SYNTH_HOSP
      T^1^1^1^3000.00^0.00
    PRC
  end
end
