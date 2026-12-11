# frozen_string_literal: true

require "test_helper"

class Corvid::PrcOverpaymentAnalyzerCbsaTest < ActiveSupport::TestCase
  TEST_DATE = Date.new(2009, 5, 4)
  FY = 2009
  CY = 2009
  CBSA = "13740"
  CBSA_WAGE_INDEX = BigDecimal("0.8961")
  RTF_FACILITY = "RTF"
  RTF_ZIP = "88101"
  APC = "5071"
  HCPCS = "12345"

  OPPS_NATIONAL = BigDecimal("1780.65")
  OPPS_CBSA = BigDecimal("1595.64")
  ASC_NATIONAL = BigDecimal("840.00")
  ASC_CBSA = BigDecimal("752.72")

  def setup
    Corvid::PrcProcedureDictionary.register(
      "OUTPATIENT_CBSA",
      hcpcs: HCPCS, apc: APC,
      description: "Synthetic outpatient for CBSA locality tests"
    )
    Corvid::PrcFacilityDictionary.register(
      RTF_FACILITY,
      name: "Rural tribal facility",
      city: "Synthetic City",
      state: "TS",
      zip: RTF_ZIP,
      locality: "99"
    )
    seed_opps_tables
    Corvid::AscFacility.create!(ccn: "ASC-VENDOR-1", effective_date: Date.new(2009, 1, 1))
  end

  def teardown
    Corvid::PrcProcedureDictionary.reset!
    Corvid::PrcFacilityDictionary.reset!
    Corvid::AscFacility.unscoped.delete_all
    cleanup_crosswalk!
  end

  # -- OPPS: facility CBSA resolves and wage row loaded ----------------------

  test "OPPS prices with facility CBSA wage index when crosswalk and wage row exist" do
    seed_crosswalk(fiscal_year: FY, zip: RTF_ZIP, cbsa: CBSA)
    seed_wage_rows(cbsa_wage_index: CBSA_WAGE_INDEX)

    result = analyze(procedure: "OUTPATIENT_CBSA", facility: RTF_FACILITY).results.first

    assert_equal :opps, result.payment_system
    assert_equal :clear, result.recovery_confidence
    assert_equal OPPS_CBSA, BigDecimal(result.medicare_equivalent.to_s)
    assert_equal CBSA, result.wage_area
    assert_equal :facility_cbsa, result.wage_area_basis
    assert_match(/wage area: CBSA 13740/, result.notes)
  end

  test "OPPS falls back to NATIONAL when facility ZIP has no crosswalk row" do
    seed_wage_rows(cbsa_wage_index: CBSA_WAGE_INDEX)

    result = analyze(procedure: "OUTPATIENT_CBSA", facility: "SEA").results.first

    assert_equal OPPS_NATIONAL, BigDecimal(result.medicare_equivalent.to_s)
    assert_equal "NATIONAL", result.wage_area
    assert_equal :national_no_cbsa, result.wage_area_basis
    assert_match(/NATIONAL fallback/, result.notes)
    assert_match(/no CBSA crosswalk row/, result.notes)
  end

  test "OPPS falls back to NATIONAL when CBSA resolves but no wage row for that CBSA" do
    seed_crosswalk(fiscal_year: FY, zip: RTF_ZIP, cbsa: CBSA)
    seed_national_wage_only

    result = analyze(procedure: "OUTPATIENT_CBSA", facility: RTF_FACILITY).results.first

    assert_equal OPPS_NATIONAL, BigDecimal(result.medicare_equivalent.to_s)
    assert_equal "NATIONAL", result.wage_area
    assert_equal :national_no_wage_index, result.wage_area_basis
    assert_match(/NATIONAL fallback/, result.notes)
    assert_match(/no wage index loaded for CBSA 13740/, result.notes)
  end

  test "OPPS uses wage_index 1.0 with nil wage_area when no IPPS wage rows are loaded" do
    Corvid::IppsHospitalRate.unscoped.delete_all

    result = analyze(procedure: "OUTPATIENT_CBSA", facility: "SEA").results.first

    assert_equal OPPS_NATIONAL, BigDecimal(result.medicare_equivalent.to_s)
    assert_nil result.wage_area
    assert_equal :no_wage_index, result.wage_area_basis
    assert_match(/no wage index loaded/, result.notes)
  end

  test "OPPS NATIONAL fallback when facility ZIP is nil" do
    Corvid::PrcFacilityDictionary.register(
      "NOZIP",
      name: "No ZIP facility",
      city: "Synthetic",
      state: "TS",
      zip: nil,
      locality: "99"
    )
    seed_wage_rows(cbsa_wage_index: CBSA_WAGE_INDEX)

    result = analyze(procedure: "OUTPATIENT_CBSA", facility: "NOZIP").results.first

    assert_equal OPPS_NATIONAL, BigDecimal(result.medicare_equivalent.to_s)
    assert_equal "NATIONAL", result.wage_area
    assert_equal :national_no_cbsa, result.wage_area_basis
    assert_match(/NATIONAL fallback/, result.notes)
    assert_match(/no CBSA crosswalk row/, result.notes)
  end

  test "OPPS ignores crosswalk row for a different federal fiscal year than the service date" do
    seed_crosswalk(fiscal_year: FY + 1, zip: RTF_ZIP, cbsa: CBSA)
    seed_wage_rows(cbsa_wage_index: CBSA_WAGE_INDEX)

    result = analyze(procedure: "OUTPATIENT_CBSA", facility: RTF_FACILITY).results.first

    assert_equal OPPS_NATIONAL, BigDecimal(result.medicare_equivalent.to_s)
    assert_equal "NATIONAL", result.wage_area
    assert_equal :national_no_cbsa, result.wage_area_basis
    assert_match(/no CBSA crosswalk row/, result.notes)
  end

  # -- ASC: same wage-area contract --------------------------------------------

  test "ASC prices with facility CBSA wage index when crosswalk and wage row exist" do
    seed_crosswalk(fiscal_year: FY, zip: RTF_ZIP, cbsa: CBSA)
    seed_wage_rows(cbsa_wage_index: CBSA_WAGE_INDEX)

    result = analyze(
      procedure: "OUTPATIENT_CBSA", facility: RTF_FACILITY, vendor_id: "ASC-VENDOR-1"
    ).results.first

    assert_equal :asc, result.payment_system
    assert_equal ASC_CBSA, BigDecimal(result.medicare_equivalent.to_s)
    assert_equal CBSA, result.wage_area
    assert_equal :facility_cbsa, result.wage_area_basis
    assert_match(/wage area: CBSA 13740/, result.notes)
  end

  test "ASC falls back to NATIONAL when facility ZIP has no crosswalk row" do
    seed_wage_rows(cbsa_wage_index: CBSA_WAGE_INDEX)

    result = analyze(
      procedure: "OUTPATIENT_CBSA", facility: "SEA", vendor_id: "ASC-VENDOR-1"
    ).results.first

    assert_equal ASC_NATIONAL, BigDecimal(result.medicare_equivalent.to_s)
    assert_equal "NATIONAL", result.wage_area
    assert_equal :national_no_cbsa, result.wage_area_basis
    assert_match(/NATIONAL fallback/, result.notes)
    assert_match(/no CBSA crosswalk row/, result.notes)
  end

  test "ASC falls back to NATIONAL when CBSA resolves but no wage row for that CBSA" do
    seed_crosswalk(fiscal_year: FY, zip: RTF_ZIP, cbsa: CBSA)
    seed_national_wage_only

    result = analyze(
      procedure: "OUTPATIENT_CBSA", facility: RTF_FACILITY, vendor_id: "ASC-VENDOR-1"
    ).results.first

    assert_equal ASC_NATIONAL, BigDecimal(result.medicare_equivalent.to_s)
    assert_equal :national_no_wage_index, result.wage_area_basis
    assert_match(/no wage index loaded for CBSA 13740/, result.notes)
  end

  test "ASC uses wage_index 1.0 with nil wage_area when no IPPS wage rows are loaded" do
    Corvid::IppsHospitalRate.unscoped.delete_all

    result = analyze(
      procedure: "OUTPATIENT_CBSA", facility: RTF_FACILITY, vendor_id: "ASC-VENDOR-1"
    ).results.first

    assert_equal ASC_NATIONAL, BigDecimal(result.medicare_equivalent.to_s)
    assert_nil result.wage_area
    assert_equal :no_wage_index, result.wage_area_basis
    assert_match(/no wage index loaded/, result.notes)
  end

  # -- IPPS unchanged: NATIONAL even when facility CBSA resolves ---------------

  test "inpatient IPPS still prices at NATIONAL wage when facility CBSA resolves" do
    seed_crosswalk(fiscal_year: FY, zip: RTF_ZIP, cbsa: CBSA)
    Corvid::IppsDrgWeight.create!(
      fiscal_year: FY, drg_code: "470", relative_weight: BigDecimal("2.0743")
    )
    seed_wage_rows(cbsa_wage_index: CBSA_WAGE_INDEX, national_base_rate: 6_000.0)

    result = analyze(procedure: "HIP_REPLACE_THR", facility: RTF_FACILITY, paid: 42_000).results.first

    assert_equal :ipps, result.payment_system
    # 2.0743 × 6000 × 1.0 (NATIONAL), not × 0.8961
    assert_equal BigDecimal("12445.80"), BigDecimal(result.medicare_equivalent.to_s)
  end

  private

  def seed_opps_tables
    Corvid::OppsApcWeight.create!(
      calendar_year: CY, apc_code: APC, relative_weight: BigDecimal("25.4378")
    )
    Corvid::OppsConversionFactor.create!(
      calendar_year: CY, locality: "NATIONAL", conversion_factor: BigDecimal("70.0")
    )
    Corvid::AscHcpcsRate.create!(
      calendar_year: CY, hcpcs_code: HCPCS, payment_indicator: "G2",
      payment_weight: BigDecimal("20.0")
    )
    Corvid::AscConversionFactor.create!(
      calendar_year: CY, locality: "NATIONAL", conversion_factor: BigDecimal("42.0")
    )
  end

  def seed_crosswalk(fiscal_year:, zip:, cbsa:)
    Corvid::ZipCbsaCrosswalk.create!(
      fiscal_year: fiscal_year, zip: zip, cbsa: cbsa, release_label: "spec_synthetic"
    )
  end

  def cleanup_crosswalk!
    return unless Corvid.const_defined?(:ZipCbsaCrosswalk, false)

    Corvid::ZipCbsaCrosswalk.unscoped.delete_all
  end

  def seed_national_wage_only
    Corvid::IppsHospitalRate.unscoped.delete_all
    Corvid::IppsHospitalRate.create!(
      fiscal_year: FY, locality: "NATIONAL",
      base_rate: 6_000.0, wage_index: BigDecimal("1.0")
    )
  end

  def seed_wage_rows(cbsa_wage_index:, national_base_rate: 6_000.0)
    Corvid::IppsHospitalRate.unscoped.delete_all
    Corvid::IppsHospitalRate.create!(
      fiscal_year: FY, locality: "NATIONAL",
      base_rate: national_base_rate, wage_index: BigDecimal("1.0")
    )
    Corvid::IppsHospitalRate.create!(
      fiscal_year: FY, locality: CBSA,
      base_rate: national_base_rate, wage_index: cbsa_wage_index
    )
  end

  def analyze(procedure:, paid: 5_000, facility: RTF_FACILITY, vendor_id: "V01", service_date: TEST_DATE)
    paid_str = format("%.2f", paid)
    sample = <<~PRC
      H^PRC_EXPORT^#{facility}^#{service_date.strftime("%Y%m%d")}^1
      O^OBL-CBSA-1^DFN001^#{vendor_id}^#{procedure}^#{service_date.strftime("%Y%m%d")}^A^#{paid_str}^#{paid_str}^0.00^0.00^#{service_date.year}
      T^1^1^0^#{paid_str}^0.00
    PRC
    report = Corvid::PrcReportParser.parse(sample)
    Corvid::PrcOverpaymentAnalyzer.analyze(report)
  end
end
