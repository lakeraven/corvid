# frozen_string_literal: true

require "bigdecimal"

Given("CMS OPPS rates for calendar year {int} are loaded for APC {string}") do |year, apc|
  Corvid::OppsApcWeight.create!(
    calendar_year: year, apc_code: apc, relative_weight: BigDecimal("25.4378")
  )
  Corvid::OppsConversionFactor.create!(
    calendar_year: year, locality: "NATIONAL", conversion_factor: BigDecimal("70.0")
  )
end

Given("CMS IPPS wage indexes for fiscal year {int} include CBSA {string} at wage index {float}") do |fy, cbsa, wage_index|
  Corvid::IppsHospitalRate.create!(
    fiscal_year: fy, locality: "NATIONAL",
    base_rate: 6_000.0, wage_index: BigDecimal("1.0")
  )
  Corvid::IppsHospitalRate.create!(
    fiscal_year: fy, locality: cbsa,
    base_rate: 6_000.0, wage_index: BigDecimal(wage_index.to_s)
  )
end

Given("the PRC procedure dictionary maps {string} to APC {string} and HCPCS {string}") do |code, apc, hcpcs|
  Corvid::PrcProcedureDictionary.register(
    code,
    hcpcs: hcpcs, apc: apc,
    description: "Synthetic outpatient procedure for CBSA BDD"
  )
end

When("I import a PRC outpatient obligation for facility {string} on {string}") do |facility_code, service_on|
  @last_obligation_id = "OBL-CBSA-BDD"
  service_date = Date.parse(service_on)
  export = <<~PRC
    H^PRC_EXPORT^#{facility_code}^#{service_date.strftime("%Y%m%d")}^1
    O^#{@last_obligation_id}^DFN001^VEND-HOSP^OUTPATIENT_CBSA_BDD^#{service_date.strftime("%Y%m%d")}^A^5000.00^3000.00^2000.00^0.00^#{service_date.year}
    P^#{@last_obligation_id}^PMT-CBSA-BDD^20090630^CHK-BDD^3000.00^SYNTH_HOSP
    T^1^1^1^3000.00^0.00
  PRC
  Corvid::TenantContext.with_tenant(@tenant) do
    Corvid::PrcImporter.import(export, source_file: "facility_cbsa_#{facility_code}.prc")
  end
end

When("I reanalyze PRC obligations for tenant {string}") do |tenant|
  Corvid::PrcImporter.reanalyze(tenant: tenant)
end

Then("the latest overpayment analysis for obligation {string} should have medicare equivalent {float}") do |obligation_id, expected|
  analysis = latest_analysis_for(obligation_id)
  assert_equal BigDecimal(expected.to_s), analysis.medicare_equivalent.to_d
end

Then("the latest overpayment analysis notes for obligation {string} should include {string}") do |obligation_id, substring|
  analysis = latest_analysis_for(obligation_id)
  assert_match Regexp.new(Regexp.escape(substring)), analysis.notes.to_s
end

def latest_analysis_for(obligation_id)
  Corvid::TenantContext.with_tenant(@tenant) do
    Corvid::PrcObligation.find_by!(obligation_id: obligation_id).latest_analysis
  end
end
