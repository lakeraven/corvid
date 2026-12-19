# frozen_string_literal: true

require "bigdecimal"
require "csv"

# Program reimbursement report (issue #183). Every number asserted here comes
# from Corvid::ProgramReimbursementReportService; the only direct read of
# Corvid::ClaimSubmission is the "sum of the stored claim amounts" comparison.
# Synthetic data only.
module ProgramReimbursementReportWorld
  PROGRAM = "state_aid_example"
  TENANT = "tnt_example"
  FACILITY = "fac_example"
  YEAR = 2026
  # The share rule's window and the report period: Q1 and Q2 of 2026.
  PERIOD_START = Date.new(YEAR, 1, 1)
  PERIOD_END = Date.new(YEAR, 6, 30)
  # A service date inside each quarter of the Background table.
  QUARTER_SERVICE_DATES = {
    "Q1" => Date.new(YEAR, 2, 10),
    "Q2" => Date.new(YEAR, 5, 10)
  }.freeze
  CSV_HEADERS = %w[group currency claim_count billed paid state_share local_share].freeze
  COULD_NOT_DETERMINE = "could not determine"

  # "180.00" -> 18000. BigDecimal, never Float (ADR 0004).
  def reimbursement_cents(text)
    (BigDecimal(text) * 100).to_i
  end

  # "state 50%, local 50%" -> { "state" => 5000, "local" => 5000 }
  def reimbursement_basis_points(description)
    description.scan(/(state|local)\s+(\d+(?:\.\d+)?)%/).to_h do |party, percent|
      [ party, (BigDecimal(percent) * 100).to_i ]
    end
  end

  def seed_reimbursement_claim!(tenant:, provider:, service_date:, billed_cents:, paid_cents:)
    @reimbursement_claim_sequence = @reimbursement_claim_sequence.to_i + 1
    sequence = @reimbursement_claim_sequence
    Corvid::TenantContext.with_tenant(tenant) do
      Corvid::ClaimSubmission.create!(
        tenant_identifier: tenant,
        facility_identifier: FACILITY,
        patient_identifier: "pt_example_#{sequence}",
        claim_identifier: "CLM_EXAMPLE_#{sequence}",
        claim_type: "professional",
        status: "paid",
        billed_amount_cents: billed_cents,
        paid_amount_cents: paid_cents,
        service_date: service_date,
        paid_date: service_date,
        provider_identifier: provider,
        submitted_at: Time.utc(YEAR, 1, 1, 12),
        currency_iso: "USD"
      )
    end
  end

  def run_reimbursement_report!
    @reimbursement_report = Corvid::TenantContext.with_tenant(TENANT) do
      Corvid::ProgramReimbursementReportService.call(
        tenant_identifier: TENANT,
        program_identifier: PROGRAM,
        service_from: PERIOD_START,
        service_to: PERIOD_END
      )
    end
  end

  def reimbursement_report
    @reimbursement_report || run_reimbursement_report!
  end

  def reimbursement_summary
    reimbursement_report.summary.fetch("USD")
  end

  # The one place the stored rows are read directly: tenant, status and
  # service-date window as the issue states them.
  def stored_reimbursement_rows
    Corvid::TenantContext.with_tenant(TENANT) do
      Corvid::ClaimSubmission
        .where(tenant_identifier: TENANT, status: "paid", service_date: PERIOD_START..PERIOD_END)
        .pluck(:provider_identifier, :service_date, :billed_amount_cents, :paid_amount_cents)
    end
  end

  def assert_reimbursement_totals_match(rows, totals, label)
    assert_equal rows.size, totals.claim_count, "#{label} claim count"
    assert_equal rows.sum { |row| row[2] }, totals.billed_cents, "#{label} billed"
    assert_equal rows.sum { |row| row[3] }, totals.paid_cents, "#{label} paid"
  end
end

World(ProgramReimbursementReportWorld)

Given("a program share rule {string} effective for the period") do |description|
  basis_points = reimbursement_basis_points(description)
  Corvid::TenantContext.with_tenant(ProgramReimbursementReportWorld::TENANT) do
    Corvid::ProgramShareRule.create!(
      tenant_identifier: ProgramReimbursementReportWorld::TENANT,
      program_identifier: ProgramReimbursementReportWorld::PROGRAM,
      state_share_basis_points: basis_points.fetch("state"),
      local_share_basis_points: basis_points.fetch("local"),
      effective_on: ProgramReimbursementReportWorld::PERIOD_START,
      effective_until: ProgramReimbursementReportWorld::PERIOD_END
    )
  end
end

Given("these paid claim submissions for tenant {string}") do |tenant, table|
  table.hashes.each do |row|
    seed_reimbursement_claim!(
      tenant: tenant,
      provider: row.fetch("provider"),
      service_date: ProgramReimbursementReportWorld::QUARTER_SERVICE_DATES.fetch(row.fetch("quarter")),
      billed_cents: reimbursement_cents(row.fetch("billed")),
      paid_cents: reimbursement_cents(row.fetch("paid"))
    )
  end
end

# Same provider, same period, a different tenant: a dropped tenant filter
# changes every total the scenarios assert.
Given("a paid claim submission for another tenant {string} in the same period") do |tenant|
  refute_equal ProgramReimbursementReportWorld::TENANT, tenant
  seed_reimbursement_claim!(
    tenant: tenant,
    provider: "Provider A",
    service_date: ProgramReimbursementReportWorld::QUARTER_SERVICE_DATES.fetch("Q1"),
    billed_cents: 900_000,
    paid_cents: 700_000
  )
end

Given("no share rule is configured for the period") do
  Corvid::ProgramShareRule.unscoped.delete_all
  assert_equal 0, Corvid::ProgramShareRule.unscoped.count
end

When("a billing coordinator runs the report for Q1 and Q2") do
  run_reimbursement_report!
end

When("the report runs") do
  run_reimbursement_report!
end

When("the report is grouped by provider") do
  @reimbursement_groups = reimbursement_report.by_provider
end

When("the report is grouped by quarter") do
  @reimbursement_groups = reimbursement_report.by_quarter
end

When("the report is exported as CSV") do
  @reimbursement_csv = reimbursement_report.to_csv(group_by: :summary)
end

Then(/^billed is (\d+\.\d{2}) and paid is (\d+\.\d{2})$/) do |billed, paid|
  assert_equal reimbursement_cents(billed), reimbursement_summary.billed_cents
  assert_equal reimbursement_cents(paid), reimbursement_summary.paid_cents
end

Then(/^the state share is (\d+\.\d{2}) and the local share is (\d+\.\d{2})$/) do |state, local|
  assert_equal :determined, reimbursement_report.shares_status
  assert_equal reimbursement_cents(state), reimbursement_summary.state_share_cents
  assert_equal reimbursement_cents(local), reimbursement_summary.local_share_cents
end

Then(/^(Provider [A-Z]) shows billed (\d+\.\d{2}) and paid (\d+\.\d{2})$/) do |provider, billed, paid|
  totals = @reimbursement_groups.fetch([ provider, "USD" ])
  assert_equal reimbursement_cents(billed), totals.billed_cents
  assert_equal reimbursement_cents(paid), totals.paid_cents
end

Then(/^(Q[1-4]) shows paid (\d+\.\d{2})$/) do |quarter, paid|
  totals = @reimbursement_groups.fetch([ "#{ProgramReimbursementReportWorld::YEAR}-#{quarter}", "USD" ])
  assert_equal reimbursement_cents(paid), totals.paid_cents
end

Then("every total equals the sum of the stored claim amounts") do
  rows = stored_reimbursement_rows
  refute_empty rows

  assert_equal [ "USD" ], reimbursement_report.summary.keys
  assert_reimbursement_totals_match(rows, reimbursement_summary, "summary")

  by_provider = rows.group_by { |row| [ row[0], "USD" ] }
  assert_equal by_provider.keys.sort, reimbursement_report.by_provider.keys.sort
  by_provider.each do |key, group|
    assert_reimbursement_totals_match(group, reimbursement_report.by_provider.fetch(key), key.first)
  end

  by_quarter = rows.group_by { |row| [ "#{row[1].year}-Q#{((row[1].month - 1) / 3) + 1}", "USD" ] }
  assert_equal by_quarter.keys.sort, reimbursement_report.by_quarter.keys.sort
  by_quarter.each do |key, group|
    assert_reimbursement_totals_match(group, reimbursement_report.by_quarter.fetch(key), key.first)
  end
end

Then("totals are shown") do
  assert_equal 3, reimbursement_summary.claim_count
  assert_equal 18_000, reimbursement_summary.billed_cents
  assert_equal 15_500, reimbursement_summary.paid_cents
end

Then("shares are reported as {string}, not 0 and not a default split") do |cell|
  assert_equal ProgramReimbursementReportWorld::COULD_NOT_DETERMINE, cell
  report = reimbursement_report

  assert_equal :could_not_determine, report.shares_status
  assert_equal :no_share_rule, report.shares_reason
  assert_nil report.share_rule
  (report.summary.values + report.by_provider.values + report.by_quarter.values).each do |totals|
    assert_nil totals.state_share_cents
    assert_nil totals.local_share_cents
    assert_equal false, totals.shares_determined?
  end

  row = CSV.parse(report.to_csv(group_by: :summary), headers: true).first
  assert_equal cell, row["state_share"]
  assert_equal cell, row["local_share"]
  assert_equal "155.00", row["paid"]
end

Then("the CSV has the reimbursement headers and the same totals") do
  assert_equal ProgramReimbursementReportWorld::CSV_HEADERS.join(","), @reimbursement_csv.lines.first.chomp

  rows = CSV.parse(@reimbursement_csv)
  assert_equal ProgramReimbursementReportWorld::CSV_HEADERS, rows.first
  assert_equal [ %w[all USD 3 180.00 155.00 77.50 77.50] ], rows.drop(1)

  summary = reimbursement_summary
  assert_equal 18_000, summary.billed_cents
  assert_equal 15_500, summary.paid_cents
  assert_equal 7_750, summary.state_share_cents
  assert_equal 7_750, summary.local_share_cents
end
