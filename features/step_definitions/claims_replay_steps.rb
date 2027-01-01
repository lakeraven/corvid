# frozen_string_literal: true

require "csv"
require "json"
require "digest"

Before("@claims_replay") do
  Corvid::CahFacility.unscoped.delete_all
  Corvid::NpiCcnCrosswalk.delete_all
end

After("@claims_replay") do
  Corvid::CahFacility.unscoped.delete_all
  Corvid::NpiCcnCrosswalk.delete_all
  Corvid::FeeScheduleEntry.delete_all
end

Given("claims replay tenant {string} with facility {string}") do |tenant, facility|
  @claims_replay_tenant = tenant
  @claims_replay_facility = facility
  Corvid::TenantContext.current_tenant_identifier = tenant
  Corvid::PrcProcedureDictionary.reset!
  Corvid::PrcFacilityDictionary.reset!
  Corvid::FeeScheduleEntry.delete_all
end

Given("claims replay has an unrelated synthetic CAH registry row effective {word}") do |iso_date|
  Corvid::CahFacility.create!(
    ccn: "991399",
    facility_name: "Unrelated synthetic CAH",
    effective_date: Date.parse(iso_date)
  )
end

Given("claims replay CAH registry is empty") do
  Corvid::CahFacility.unscoped.delete_all
end

Given("claims replay CAH facility {string} is effective from {word}") do |ccn, iso_date|
  Corvid::CahFacility.create!(
    ccn: ccn,
    facility_name: "Synthetic CAH",
    effective_date: Date.parse(iso_date)
  )
end

Given("claims replay CAH facility NPI {string} is effective from {word}") do |npi, iso_date|
  Corvid::CahFacility.create!(
    npi: npi,
    facility_name: "Synthetic NPI-only CAH",
    effective_date: Date.parse(iso_date)
  )
end

Given(
  "claims replay NPI CCN crosswalk from NPI {string} to CCN {string} is effective from {word}"
) do |npi, ccn, iso_date|
  Corvid::NpiCcnCrosswalk.create!(
    npi: npi,
    ccn: ccn,
    effective_date: Date.parse(iso_date)
  )
end

Given("the claims replay PFS rate for CPT 99213 is prepared for service date {word}") do |iso_date|
  Corvid::FeeScheduleEntry.create!(
    cpt_code: "99213",
    locality: "02",
    effective_date: Date.parse(iso_date),
    work_rvu: 1.0,
    pe_rvu: 0,
    mp_rvu: 0,
    work_gpci: 1.0,
    pe_gpci: 1.0,
    mp_gpci: 1.0,
    conversion_factor: 120.0,
    release_label: "cms_pfs_fy2001_example"
  )
end

Given("claims replay has no PFS rate for calendar year {int} for CPT 99213") do |_year|
  Corvid::FeeScheduleEntry.delete_all
  Corvid::FeeScheduleEntry.create!(
    cpt_code: "99213",
    locality: "02",
    effective_date: Date.new(2000, 1, 1),
    work_rvu: 1.0,
    pe_rvu: 0,
    mp_rvu: 0,
    work_gpci: 1.0,
    pe_gpci: 1.0,
    mp_gpci: 1.0,
    conversion_factor: 120.0,
    release_label: "cms_pfs_fy2000_example"
  )
end

Given(
  "claims replay obligation {string} was paid {float} for procedure {word} on {word} with vendor_id {string}"
) do |obligation_id, paid_amount, procedure, iso_date, vendor_id|
  service_date = Date.parse(iso_date)
  cents = (paid_amount * 100).round
  Corvid::TenantContext.with_tenant(@claims_replay_tenant) do
    ob = Corvid::PrcObligation.create!(
      facility_identifier: @claims_replay_facility,
      obligation_id: obligation_id,
      patient_dfn: "SYNTHDFN",
      vendor_id: vendor_id,
      procedure_code: procedure,
      service_date: service_date,
      billed_amount_cents: cents,
      paid_amount_cents: cents,
      fiscal_year: 2001,
      source_file: "fy01.prc",
      imported_at: Time.current
    )
    Corvid::PrcPayment.create!(
      prc_obligation: ob,
      payment_id: "PMT-#{obligation_id}",
      amount_cents: cents,
      paid_date: service_date
    )
  end
end

Given(
  "claims replay obligation {string} was paid {float} for procedure {word} on {word}"
) do |obligation_id, paid_amount, procedure, iso_date|
  service_date = Date.parse(iso_date)
  cents = (paid_amount * 100).round
  Corvid::TenantContext.with_tenant(@claims_replay_tenant) do
    ob = Corvid::PrcObligation.create!(
      facility_identifier: @claims_replay_facility,
      obligation_id: obligation_id,
      patient_dfn: "SYNTHDFN",
      vendor_id: "990001",
      procedure_code: procedure,
      service_date: service_date,
      billed_amount_cents: cents,
      paid_amount_cents: cents,
      fiscal_year: 2001,
      source_file: "fy01.prc",
      imported_at: Time.current
    )
    Corvid::PrcPayment.create!(
      prc_obligation: ob,
      payment_id: "PMT-#{obligation_id}",
      amount_cents: cents,
      paid_date: service_date
    )
  end
end

Given(
  "claims replay obligation {string} was paid {float} for inpatient procedure {word} on {word}"
) do |obligation_id, paid_amount, procedure, iso_date|
  step "claims replay obligation \"#{obligation_id}\" was paid #{paid_amount} for procedure #{procedure} on #{iso_date}"
end

When("I run claims replay for tenant {string} federal fiscal year {int}") do |tenant, fy|
  @claims_replay_report = Corvid::Claims::Replay.run(tenant: tenant, fiscal_year: fy)
end

Then(
  "the claims replay row for {string} shows paid {string} and allowed {string}"
) do |obligation_id, paid, allowed|
  row = claims_replay_row(obligation_id)
  assert_equal paid, row[:paid]
  assert_equal allowed, row[:allowed]
end

Then("the claims replay row for {string} shows difference {string}") do |obligation_id, difference|
  row = claims_replay_row(obligation_id)
  assert_equal difference, row[:difference]
end

Then("the claims replay row for {string} cites rate release {string}") do |obligation_id, release|
  row = claims_replay_row(obligation_id)
  assert_equal release, row[:rate_source_release]
end

Then("the claims replay pricing check for {string} is {string}") do |obligation_id, expected|
  csv_col = @claims_replay_report.to_csv
  table = CSV.parse(csv_col, headers: true)
  csv_row = table.find { |r| r["obligation_id"] == obligation_id }
  assert_equal expected, csv_row["check_pricing"]
end

Then(
  "the claims replay row for {string} cannot determine allowed with reason {string}"
) do |obligation_id, reason|
  row = claims_replay_row(obligation_id)
  assert_nil row[:allowed]
  assert_equal reason, row[:allowed_unavailable_reason]
  assert_equal "could_not_determine", row[:checks]["pricing"][:status]
  assert_equal reason, row[:checks]["pricing"][:missing]
end

Then("the claims replay summary lists {int} claim as not priced") do |count|
  assert_equal count, @claims_replay_report.summary[:not_priced]
end

Then("the claims replay summary total allowed is empty") do
  assert_equal({}, @claims_replay_report.summary[:total_allowed])
end

PAYMENT_SURFACE_TABLES = %w[
  corvid_prc_obligations
  corvid_prc_payments
  corvid_prc_overpayment_analyses
  corvid_payments
  corvid_billing_transactions
].freeze

Given("claims replay payment surface checksums are recorded") do
  @claims_replay_surface_before = claims_replay_table_digests
end

Then("claims replay payment surface checksums are unchanged") do
  after = claims_replay_table_digests
  PAYMENT_SURFACE_TABLES.each do |table|
    assert_equal @claims_replay_surface_before[table], after[table], "#{table} changed after replay"
  end
end

Then("the claims replay CSV export has no patient identifier columns") do
  csv = @claims_replay_report.to_csv
  table = CSV.parse(csv, headers: true)
  forbidden = %w[patient_dfn patient_identifier vendor_name procedure_code service_date]
  forbidden.each do |col|
    refute_includes table.headers, col
  end
  refute_match(/patient/i, table.headers.join(","))
end

Then("the claims replay JSON export has no patient identifier fields") do
  json = @claims_replay_report.to_json
  refute_match(/patient_dfn/i, json)
  refute_match(/patient_identifier/i, json)
end

def claims_replay_row(obligation_id)
  row = @claims_replay_report.rows.find { |r| r[:obligation_id] == obligation_id }
  refute_nil row, "missing replay row #{obligation_id}"
  row
end

def claims_replay_table_digests
  PAYMENT_SURFACE_TABLES.index_with { |table| claims_replay_digest(table) }
end

def claims_replay_digest(table_name)
  conn = ActiveRecord::Base.connection
  columns = conn.columns(table_name).map(&:name).sort
  sql = "SELECT #{columns.map { |c| conn.quote_column_name(c) }.join(', ')} FROM #{table_name} ORDER BY id"
  payload = conn.select_rows(sql).map { |row| row.join("\t") }.join("\n")
  {
    count: conn.select_value("SELECT COUNT(*) FROM #{table_name}").to_i,
    digest: Digest::SHA256.hexdigest(payload)
  }
end
