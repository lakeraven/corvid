# frozen_string_literal: true

require "test_helper"
require "csv"

# Issue #183: read-only program reimbursement report over paid claim
# submissions. Stored amounts are restated, shares come from a configured,
# dated Corvid::ProgramShareRule, and anything the report cannot determine is
# reported as such -- never as 0 and never as a default split.
# Synthetic data only.
class Corvid::ProgramReimbursementReportServiceTest < ActiveSupport::TestCase
  TENANT = "tnt_example"
  OTHER_TENANT = "tnt_other_example"
  PROGRAM = "state_aid_example"
  OTHER_PROGRAM = "other_aid_example"
  FACILITY = "fac_example"

  Q1_START = Date.new(2026, 1, 1)
  Q1_END = Date.new(2026, 3, 31)
  Q2_START = Date.new(2026, 4, 1)
  Q2_END = Date.new(2026, 6, 30)
  YEAR_END = Date.new(2026, 12, 31)

  CSV_HEADER = "group,currency,claim_count,billed,paid,state_share,local_share"
  COULD_NOT_DETERMINE = "could not determine"

  setup do
    # Not covered by clean_corvid_tables!.
    Corvid::ProgramShareRule.unscoped.delete_all
    @claim_sequence = 0
  end

  teardown do
    Corvid::ProgramShareRule.unscoped.delete_all if Corvid.const_defined?(:ProgramShareRule)
  end

  # --- The issue's three-claim scenario --------------------------------------

  test "summary restates billed 180.00 and paid 155.00 with 77.50 / 77.50 shares" do
    seed_issue_scenario!

    report = run_report
    usd = report.summary.fetch("USD")

    assert_equal [ "USD" ], report.summary.keys
    assert_equal 3, usd.claim_count
    assert_equal 18_000, usd.billed_cents
    assert_equal 15_500, usd.paid_cents
    assert_equal 7_750, usd.state_share_cents
    assert_equal 7_750, usd.local_share_cents
    assert_equal true, usd.shares_determined?
    assert_nil usd.shares_reason
    assert_equal :determined, report.shares_status
    assert_nil report.shares_reason
  end

  test "grouped by provider: Provider A shows billed 130.00 and paid 105.00" do
    seed_issue_scenario!

    by_provider = run_report.by_provider

    assert_equal [ [ "Provider A", "USD" ], [ "Provider B", "USD" ] ], by_provider.keys.sort
    provider_a = by_provider.fetch([ "Provider A", "USD" ])
    assert_equal 2, provider_a.claim_count
    assert_equal 13_000, provider_a.billed_cents
    assert_equal 10_500, provider_a.paid_cents
    assert_equal 5_250, provider_a.state_share_cents
    assert_equal 5_250, provider_a.local_share_cents

    provider_b = by_provider.fetch([ "Provider B", "USD" ])
    assert_equal 1, provider_b.claim_count
    assert_equal 5_000, provider_b.billed_cents
    assert_equal 5_000, provider_b.paid_cents
    assert_equal 2_500, provider_b.state_share_cents
    assert_equal 2_500, provider_b.local_share_cents
  end

  test "grouped by quarter: 2026-Q1 shows paid 130.00" do
    seed_issue_scenario!

    by_quarter = run_report.by_quarter

    assert_equal [ [ "2026-Q1", "USD" ], [ "2026-Q2", "USD" ] ], by_quarter.keys.sort
    q1 = by_quarter.fetch([ "2026-Q1", "USD" ])
    assert_equal 2, q1.claim_count
    assert_equal 15_000, q1.billed_cents
    assert_equal 13_000, q1.paid_cents
    assert_equal 6_500, q1.state_share_cents
    assert_equal 6_500, q1.local_share_cents

    q2 = by_quarter.fetch([ "2026-Q2", "USD" ])
    assert_equal 1, q2.claim_count
    assert_equal 3_000, q2.billed_cents
    assert_equal 2_500, q2.paid_cents
  end

  test "quarter keys follow the calendar quarter of service_date" do
    create_rule!
    create_claim!(service_date: Date.new(2026, 3, 31), paid_cents: 100)
    create_claim!(service_date: Date.new(2026, 4, 1), paid_cents: 200)
    create_claim!(service_date: Date.new(2026, 7, 1), paid_cents: 300)
    create_claim!(service_date: Date.new(2026, 12, 31), paid_cents: 400)

    by_quarter = run_report(service_to: YEAR_END).by_quarter

    assert_equal(
      { "2026-Q1" => 100, "2026-Q2" => 200, "2026-Q3" => 300, "2026-Q4" => 400 },
      by_quarter.to_h { |(quarter, _currency), totals| [ quarter, totals.paid_cents ] }
    )
  end

  test "every total equals the sum of the stored claim amounts" do
    seed_issue_scenario!

    report = run_report
    stored = with_tenant(TENANT) do
      Corvid::ClaimSubmission.where(status: "paid", service_date: Q1_START..Q2_END)
                             .pluck(:provider_identifier, :billed_amount_cents, :paid_amount_cents)
    end

    assert_equal stored.sum { |row| row[1] }, report.summary.fetch("USD").billed_cents
    assert_equal stored.sum { |row| row[2] }, report.summary.fetch("USD").paid_cents
    stored.group_by(&:first).each do |provider, rows|
      totals = report.by_provider.fetch([ provider, "USD" ])
      assert_equal rows.sum { |row| row[1] }, totals.billed_cents
      assert_equal rows.sum { |row| row[2] }, totals.paid_cents
    end
  end

  test "the report object is frozen" do
    seed_issue_scenario!

    assert_predicate run_report, :frozen?
  end

  test "no matching claims gives empty summary and groups" do
    create_rule!

    report = run_report

    assert_equal({}, report.summary)
    assert_equal({}, report.by_provider)
    assert_equal({}, report.by_quarter)
  end

  # --- Which claims are read -------------------------------------------------

  test "service_date boundaries are inclusive and one day outside is excluded" do
    create_rule!
    from = Date.new(2026, 2, 1)
    to = Date.new(2026, 2, 28)
    create_claim!(provider: "Provider A", service_date: from, billed_cents: 1_000, paid_cents: 700)
    create_claim!(provider: "Provider B", service_date: to, billed_cents: 2_000, paid_cents: 1_100)
    create_claim!(provider: "Provider C", service_date: from - 1, billed_cents: 40_000, paid_cents: 30_000)
    create_claim!(provider: "Provider C", service_date: to + 1, billed_cents: 50_000, paid_cents: 20_000)

    report = run_report(service_from: from, service_to: to)
    usd = report.summary.fetch("USD")

    assert_equal 2, usd.claim_count
    assert_equal 3_000, usd.billed_cents
    assert_equal 1_800, usd.paid_cents
    assert_equal [ [ "Provider A", "USD" ], [ "Provider B", "USD" ] ], report.by_provider.keys.sort
  end

  test "a single-day range is accepted and reads that day only" do
    create_rule!
    day = Date.new(2026, 2, 14)
    create_claim!(service_date: day, billed_cents: 900, paid_cents: 600)
    create_claim!(service_date: day + 1, billed_cents: 7_000, paid_cents: 5_000)

    usd = run_report(service_from: day, service_to: day).summary.fetch("USD")

    assert_equal 1, usd.claim_count
    assert_equal 600, usd.paid_cents
  end

  test "a claim paid inside the range for a service outside it is excluded" do
    create_rule!
    from = Date.new(2026, 2, 1)
    to = Date.new(2026, 2, 28)
    create_claim!(service_date: Date.new(2026, 2, 10), paid_date: Date.new(2026, 2, 20),
                  billed_cents: 1_000, paid_cents: 800)
    create_claim!(service_date: Date.new(2026, 1, 15), paid_date: Date.new(2026, 2, 15),
                  billed_cents: 60_000, paid_cents: 60_000)

    usd = run_report(service_from: from, service_to: to).summary.fetch("USD")

    assert_equal 1, usd.claim_count
    assert_equal 1_000, usd.billed_cents
    assert_equal 800, usd.paid_cents
  end

  test "a claim serviced inside the range but paid after it is still included" do
    create_rule!
    create_claim!(service_date: Date.new(2026, 2, 10), paid_date: Date.new(2026, 9, 1),
                  billed_cents: 1_000, paid_cents: 800)

    usd = run_report(service_from: Date.new(2026, 2, 1), service_to: Date.new(2026, 2, 28)).summary.fetch("USD")

    assert_equal 1, usd.claim_count
    assert_equal 800, usd.paid_cents
  end

  test "every status other than paid is excluded even with amounts set" do
    create_rule!
    create_claim!(billed_cents: 1_000, paid_cents: 800)
    non_paid = Corvid::ClaimSubmission::STATUSES - [ "paid" ]
    non_paid.each do |status|
      create_claim!(status: status, provider: "Provider C", billed_cents: 70_000, paid_cents: 70_000)
    end

    report = run_report
    usd = report.summary.fetch("USD")

    assert_equal 7, non_paid.size
    assert_equal 1, usd.claim_count
    assert_equal 1_000, usd.billed_cents
    assert_equal 800, usd.paid_cents
    assert_equal [ [ "Provider A", "USD" ] ], report.by_provider.keys
  end

  # --- Tenant isolation ------------------------------------------------------

  test "another tenant's paid claim is never counted" do
    seed_issue_scenario!
    create_claim!(tenant: OTHER_TENANT, provider: "Provider A", billed_cents: 900_000, paid_cents: 900_000)

    usd = run_report.summary.fetch("USD")

    assert_equal 3, usd.claim_count
    assert_equal 18_000, usd.billed_cents
    assert_equal 15_500, usd.paid_cents
  end

  test "the tenant filter is explicit: the ambient tenant context does not change the report" do
    seed_issue_scenario!
    create_claim!(tenant: OTHER_TENANT, provider: "Provider A", billed_cents: 900_000, paid_cents: 900_000)
    create_rule!(tenant: OTHER_TENANT, state_bp: 9_000, local_bp: 1_000)

    [ TENANT, OTHER_TENANT ].each do |ambient|
      report = run_report(ambient: ambient)
      usd = report.summary.fetch("USD")

      assert_equal 3, usd.claim_count, "ambient tenant #{ambient}"
      assert_equal 18_000, usd.billed_cents, "ambient tenant #{ambient}"
      assert_equal 15_500, usd.paid_cents, "ambient tenant #{ambient}"
      assert_equal 7_750, usd.state_share_cents, "ambient tenant #{ambient}"
      assert_equal 7_750, usd.local_share_cents, "ambient tenant #{ambient}"
      assert_equal TENANT, report.share_rule.tenant_identifier, "ambient tenant #{ambient}"
      assert_equal 10_500, report.by_provider.fetch([ "Provider A", "USD" ]).paid_cents, "ambient tenant #{ambient}"
    end
  end

  test "the ambient tenant's own data is not reported when another tenant is asked for" do
    seed_issue_scenario!
    create_claim!(tenant: OTHER_TENANT, provider: "Provider B", billed_cents: 4_000, paid_cents: 3_000)
    create_rule!(tenant: OTHER_TENANT, state_bp: 9_000, local_bp: 1_000)

    report = run_report(tenant: OTHER_TENANT, ambient: TENANT)
    usd = report.summary.fetch("USD")

    assert_equal 1, usd.claim_count
    assert_equal 4_000, usd.billed_cents
    assert_equal 3_000, usd.paid_cents
    assert_equal 2_700, usd.state_share_cents
    assert_equal 300, usd.local_share_cents
    assert_equal [ [ "Provider B", "USD" ] ], report.by_provider.keys
  end

  test "another tenant's share rule is never used" do
    seed_issue_scenario!(rule: false)
    create_rule!(tenant: OTHER_TENANT)

    [ TENANT, OTHER_TENANT ].each do |ambient|
      report = run_report(ambient: ambient)

      assert_undetermined_shares report, :no_share_rule
      assert_equal 15_500, report.summary.fetch("USD").paid_cents
    end
  end

  # --- Share rule selection --------------------------------------------------

  test "the selected rule is exposed and its split is applied" do
    seed_issue_scenario!(rule: false)
    rule = create_rule!(state_bp: 6_000, local_bp: 4_000)

    report = run_report
    usd = report.summary.fetch("USD")

    assert_equal rule.id, report.share_rule.id
    assert_equal :determined, report.shares_status
    assert_equal 9_300, usd.state_share_cents
    assert_equal 6_200, usd.local_share_cents
  end

  test "a rule exactly as wide as the range covers it" do
    seed_issue_scenario!(rule: false)
    create_rule!(effective_on: Q1_START, effective_until: Q2_END)

    report = run_report

    assert_equal :determined, report.shares_status
    assert_equal 7_750, report.summary.fetch("USD").state_share_cents
  end

  test "no share rule: totals are shown and shares could not be determined" do
    seed_issue_scenario!(rule: false)

    report = run_report

    assert_undetermined_shares report, :no_share_rule
    assert_nil report.share_rule
    usd = report.summary.fetch("USD")
    assert_equal 3, usd.claim_count
    assert_equal 18_000, usd.billed_cents
    assert_equal 15_500, usd.paid_cents
    assert_equal 10_500, report.by_provider.fetch([ "Provider A", "USD" ]).paid_cents
    assert_equal 13_000, report.by_quarter.fetch([ "2026-Q1", "USD" ]).paid_cents
  end

  test "a rule that ended before the range or starts after it is no rule" do
    seed_issue_scenario!(rule: false)
    create_rule!(effective_on: Date.new(2025, 1, 1), effective_until: Date.new(2025, 12, 31))
    create_rule!(effective_on: Date.new(2026, 7, 1), effective_until: YEAR_END)

    report = run_report

    assert_undetermined_shares report, :no_share_rule
    assert_equal 15_500, report.summary.fetch("USD").paid_cents
  end

  test "another program's rule is ignored" do
    seed_issue_scenario!(rule: false)
    create_rule!(program: OTHER_PROGRAM)

    report = run_report

    assert_undetermined_shares report, :no_share_rule
    assert_nil report.share_rule
  end

  test "another program's rule does not make the program's own rule ambiguous" do
    seed_issue_scenario!
    create_rule!(program: OTHER_PROGRAM, state_bp: 9_000, local_bp: 1_000)

    report = run_report

    assert_equal :determined, report.shares_status
    assert_equal PROGRAM, report.share_rule.program_identifier
    assert_equal 7_750, report.summary.fetch("USD").state_share_cents
  end

  test "two rules overlapping the range are ambiguous, even when together they cover it" do
    seed_issue_scenario!(rule: false)
    create_rule!(effective_on: Q1_START, effective_until: Q1_END)
    create_rule!(effective_on: Q2_START, effective_until: Q2_END, state_bp: 6_000, local_bp: 4_000)

    report = run_report

    assert_undetermined_shares report, :ambiguous_share_rule
    assert_nil report.share_rule
    usd = report.summary.fetch("USD")
    assert_equal 18_000, usd.billed_cents
    assert_equal 15_500, usd.paid_cents
  end

  test "a rule covering only the start of the range does not determine shares" do
    seed_issue_scenario!(rule: false)
    create_rule!(effective_on: Q1_START, effective_until: Q1_END)

    report = run_report

    assert_undetermined_shares report, :share_rule_does_not_cover_range
    usd = report.summary.fetch("USD")
    assert_equal 18_000, usd.billed_cents
    assert_equal 15_500, usd.paid_cents
  end

  test "a rule covering only the end of the range does not determine shares" do
    seed_issue_scenario!(rule: false)
    create_rule!(effective_on: Date.new(2026, 1, 2), effective_until: YEAR_END)

    report = run_report

    assert_undetermined_shares report, :share_rule_does_not_cover_range
    assert_equal 15_500, report.summary.fetch("USD").paid_cents
  end

  test "a rule one day short at the end of the range does not determine shares" do
    seed_issue_scenario!(rule: false)
    create_rule!(effective_on: Q1_START, effective_until: Q2_END - 1)

    assert_undetermined_shares run_report, :share_rule_does_not_cover_range
  end

  # --- Share arithmetic ------------------------------------------------------

  test "stored state and county share columns are not read" do
    create_rule!
    create_claim!(provider: "Provider A", billed_cents: 10_000, paid_cents: 8_000,
                  state_share_cents: 999_999, county_share_cents: 1)
    create_claim!(provider: "Provider B", billed_cents: 5_000, paid_cents: 5_000,
                  state_share_cents: 0, county_share_cents: 0)

    report = run_report
    usd = report.summary.fetch("USD")

    assert_equal 6_500, usd.state_share_cents
    assert_equal 6_500, usd.local_share_cents
    assert_equal 4_000, report.by_provider.fetch([ "Provider A", "USD" ]).state_share_cents
    assert_equal 4_000, report.by_provider.fetch([ "Provider A", "USD" ]).local_share_cents
    assert_equal 2_500, report.by_provider.fetch([ "Provider B", "USD" ]).state_share_cents
    assert_equal 2_500, report.by_provider.fetch([ "Provider B", "USD" ]).local_share_cents
  end

  test "stored share columns do not stand in for a missing rule" do
    create_claim!(billed_cents: 10_000, paid_cents: 8_000, state_share_cents: 4_800, county_share_cents: 3_200)

    report = run_report

    assert_undetermined_shares report, :no_share_rule
  end

  test "a 3333 / 6667 split rounds each claim half up and gives the remainder to local" do
    create_rule!(state_bp: 3_333, local_bp: 6_667)
    create_claim!(provider: "Provider A", billed_cents: 1, paid_cents: 1)
    create_claim!(provider: "Provider B", billed_cents: 3, paid_cents: 3)
    create_claim!(provider: "Provider C", billed_cents: 101, paid_cents: 101)

    report = run_report

    assert_shares report.by_provider.fetch([ "Provider A", "USD" ]), state: 0, local: 1
    assert_shares report.by_provider.fetch([ "Provider B", "USD" ]), state: 1, local: 2
    assert_shares report.by_provider.fetch([ "Provider C", "USD" ]), state: 34, local: 67
    assert_shares report.summary.fetch("USD"), state: 35, local: 70
    assert_shares_sum_to_paid report
  end

  test "a 50 / 50 split on an odd paid amount rounds the state share half up" do
    create_rule!
    create_claim!(provider: "Provider A", billed_cents: 155, paid_cents: 155)
    create_claim!(provider: "Provider B", billed_cents: 5, paid_cents: 5)

    report = run_report

    assert_shares report.by_provider.fetch([ "Provider A", "USD" ]), state: 78, local: 77
    assert_shares report.by_provider.fetch([ "Provider B", "USD" ]), state: 3, local: 2
    assert_shares report.summary.fetch("USD"), state: 81, local: 79
    assert_shares_sum_to_paid report
  end

  test "group shares are sums of per-claim shares, not a split of the group total" do
    create_rule!
    3.times { create_claim!(provider: "Provider A", service_date: Date.new(2026, 2, 10), billed_cents: 1, paid_cents: 1) }

    report = run_report

    # Per claim: 1 cent -> state 1, local 0. Splitting the 3-cent total would give 2 / 1.
    assert_shares report.summary.fetch("USD"), state: 3, local: 0
    assert_shares report.by_provider.fetch([ "Provider A", "USD" ]), state: 3, local: 0
    assert_shares report.by_quarter.fetch([ "2026-Q1", "USD" ]), state: 3, local: 0
    assert_shares_sum_to_paid report
  end

  test "state plus local equals paid at every level across mixed groups" do
    create_rule!(state_bp: 3_333, local_bp: 6_667)
    [ 1, 3, 101, 155, 7_777, 12_345 ].each_with_index do |paid, index|
      create_claim!(provider: "Provider #{%w[A B C][index % 3]}",
                    service_date: index.even? ? Date.new(2026, 2, 10) : Date.new(2026, 5, 10),
                    billed_cents: paid + 10, paid_cents: paid)
    end

    report = run_report

    assert_equal 6, report.summary.fetch("USD").claim_count
    assert_shares_sum_to_paid report
  end

  test "a 0 / 100 rule gives the state nothing and local everything" do
    create_rule!(state_bp: 0, local_bp: 10_000)
    create_claim!(billed_cents: 155, paid_cents: 155)

    usd = run_report.summary.fetch("USD")

    assert_shares usd, state: 0, local: 155
    assert_equal true, usd.shares_determined?
  end

  test "amounts are Integers, never Floats" do
    seed_issue_scenario!

    report = run_report
    all_totals(report).each do |totals|
      %i[claim_count billed_cents paid_cents state_share_cents local_share_cents].each do |field|
        assert_kind_of Integer, totals.public_send(field), field.to_s
      end
    end
  end

  # --- Missing amounts -------------------------------------------------------

  test "a paid claim with no paid amount makes paid and shares undetermined, never 0" do
    create_rule!
    create_claim!(provider: "Provider A", service_date: Date.new(2026, 2, 10), billed_cents: 10_000, paid_cents: 8_000)
    create_claim!(provider: "Provider B", service_date: Date.new(2026, 5, 10), billed_cents: 5_000, paid_cents: nil)

    report = run_report
    usd = report.summary.fetch("USD")

    assert_equal 2, usd.claim_count
    assert_equal 15_000, usd.billed_cents
    assert_nil usd.paid_cents
    assert_nil usd.state_share_cents
    assert_nil usd.local_share_cents
    assert_equal false, usd.shares_determined?
    assert_equal :missing_paid_amount, usd.shares_reason
    # The rule itself was found; the gap is in the claim data.
    assert_equal :determined, report.shares_status
    assert_nil report.shares_reason

    provider_b = report.by_provider.fetch([ "Provider B", "USD" ])
    assert_equal 1, provider_b.claim_count
    assert_equal 5_000, provider_b.billed_cents
    assert_nil provider_b.paid_cents
    assert_nil provider_b.state_share_cents
    assert_nil provider_b.local_share_cents
    assert_equal false, provider_b.shares_determined?
    assert_equal :missing_paid_amount, provider_b.shares_reason

    q2 = report.by_quarter.fetch([ "2026-Q2", "USD" ])
    assert_nil q2.paid_cents
    assert_equal :missing_paid_amount, q2.shares_reason
  end

  test "a missing paid amount does not hide the groups that have every amount" do
    create_rule!
    create_claim!(provider: "Provider A", service_date: Date.new(2026, 2, 10), billed_cents: 10_000, paid_cents: 8_000)
    create_claim!(provider: "Provider B", service_date: Date.new(2026, 5, 10), billed_cents: 5_000, paid_cents: nil)

    report = run_report

    provider_a = report.by_provider.fetch([ "Provider A", "USD" ])
    assert_equal 8_000, provider_a.paid_cents
    assert_shares provider_a, state: 4_000, local: 4_000
    assert_equal true, provider_a.shares_determined?
    assert_nil provider_a.shares_reason
    assert_equal 8_000, report.by_quarter.fetch([ "2026-Q1", "USD" ]).paid_cents
  end

  test "a paid claim with no billed amount makes billed undetermined but keeps paid and shares" do
    create_rule!
    create_claim!(provider: "Provider A", billed_cents: 10_000, paid_cents: 8_000)
    create_claim!(provider: "Provider B", billed_cents: nil, paid_cents: 5_000)

    report = run_report
    usd = report.summary.fetch("USD")

    assert_equal 2, usd.claim_count
    assert_nil usd.billed_cents
    assert_equal 13_000, usd.paid_cents
    assert_shares usd, state: 6_500, local: 6_500
    assert_equal true, usd.shares_determined?

    provider_b = report.by_provider.fetch([ "Provider B", "USD" ])
    assert_equal 1, provider_b.claim_count
    assert_nil provider_b.billed_cents
    assert_equal 5_000, provider_b.paid_cents
    assert_equal 10_000, report.by_provider.fetch([ "Provider A", "USD" ]).billed_cents
  end

  test "a missing paid amount in one currency leaves the other currency determined" do
    create_rule!
    create_claim!(provider: "Provider A", currency: "USD", billed_cents: 10_000, paid_cents: nil)
    create_claim!(provider: "Provider A", currency: "JOD", billed_cents: 12_345, paid_cents: 10_000)

    report = run_report

    assert_nil report.summary.fetch("USD").paid_cents
    assert_equal :missing_paid_amount, report.summary.fetch("USD").shares_reason
    jod = report.summary.fetch("JOD")
    assert_equal 10_000, jod.paid_cents
    assert_shares jod, state: 5_000, local: 5_000
    assert_equal true, jod.shares_determined?
  end

  # --- Currencies ------------------------------------------------------------

  test "USD and JOD are reported side by side and never summed together" do
    create_rule!
    create_claim!(provider: "Provider A", currency: "USD", service_date: Date.new(2026, 2, 10),
                  billed_cents: 10_000, paid_cents: 8_000)
    create_claim!(provider: "Provider A", currency: "JOD", service_date: Date.new(2026, 2, 11),
                  billed_cents: 12_345, paid_cents: 10_001)
    create_claim!(provider: "Provider B", currency: "JOD", service_date: Date.new(2026, 5, 10),
                  billed_cents: 2_000, paid_cents: 1_000)

    report = run_report

    assert_equal %w[JOD USD], report.summary.keys.sort
    usd = report.summary.fetch("USD")
    assert_equal 1, usd.claim_count
    assert_equal 10_000, usd.billed_cents
    assert_equal 8_000, usd.paid_cents
    assert_shares usd, state: 4_000, local: 4_000

    jod = report.summary.fetch("JOD")
    assert_equal 2, jod.claim_count
    assert_equal 14_345, jod.billed_cents
    assert_equal 11_001, jod.paid_cents
    assert_shares jod, state: 5_501, local: 5_500

    assert_equal(
      [ [ "Provider A", "JOD" ], [ "Provider A", "USD" ], [ "Provider B", "JOD" ] ],
      report.by_provider.keys.sort
    )
    assert_equal 8_000, report.by_provider.fetch([ "Provider A", "USD" ]).paid_cents
    assert_equal 10_001, report.by_provider.fetch([ "Provider A", "JOD" ]).paid_cents
    assert_equal(
      [ [ "2026-Q1", "JOD" ], [ "2026-Q1", "USD" ], [ "2026-Q2", "JOD" ] ],
      report.by_quarter.keys.sort
    )
    assert_equal 10_001, report.by_quarter.fetch([ "2026-Q1", "JOD" ]).paid_cents
    assert_shares_sum_to_paid report
  end

  # --- Arguments -------------------------------------------------------------

  test "blank tenant_identifier raises ArgumentError" do
    [ nil, "", "  " ].each do |blank|
      assert_raises(ArgumentError, "tenant #{blank.inspect}") { run_report(tenant: blank) }
    end
  end

  test "blank program_identifier raises ArgumentError" do
    [ nil, "", "  " ].each do |blank|
      assert_raises(ArgumentError, "program #{blank.inspect}") { run_report(program: blank) }
    end
  end

  test "nil service_from raises ArgumentError" do
    assert_raises(ArgumentError) { run_report(service_from: nil) }
  end

  test "nil service_to raises ArgumentError" do
    assert_raises(ArgumentError) { run_report(service_to: nil) }
  end

  test "service_from after service_to raises ArgumentError" do
    assert_raises(ArgumentError) { run_report(service_from: Q2_END, service_to: Q1_START) }
    assert_raises(ArgumentError) { run_report(service_from: Q1_START + 1, service_to: Q1_START) }
  end

  # --- CSV -------------------------------------------------------------------

  test "summary CSV has the reimbursement header and the same totals" do
    seed_issue_scenario!

    csv = run_report.to_csv(group_by: :summary)

    assert_kind_of String, csv
    assert_equal CSV_HEADER, csv.lines.first.chomp
    assert_equal(
      [ CSV_HEADER.split(","), %w[all USD 3 180.00 155.00 77.50 77.50] ],
      CSV.parse(csv)
    )
  end

  test "to_csv defaults to the summary" do
    seed_issue_scenario!
    report = run_report

    assert_equal report.to_csv(group_by: :summary), report.to_csv
  end

  test "provider CSV has one row per provider" do
    seed_issue_scenario!

    rows = CSV.parse(run_report.to_csv(group_by: :provider))

    assert_equal(
      [
        CSV_HEADER.split(","),
        [ "Provider A", "USD", "2", "130.00", "105.00", "52.50", "52.50" ],
        [ "Provider B", "USD", "1", "50.00", "50.00", "25.00", "25.00" ]
      ],
      rows
    )
  end

  test "quarter CSV has one row per quarter" do
    seed_issue_scenario!

    rows = CSV.parse(run_report.to_csv(group_by: :quarter))

    assert_equal(
      [
        CSV_HEADER.split(","),
        %w[2026-Q1 USD 2 150.00 130.00 65.00 65.00],
        %w[2026-Q2 USD 1 30.00 25.00 12.50 12.50]
      ],
      rows
    )
  end

  test "CSV rows are ordered by group then currency whatever the insert order" do
    create_rule!
    create_claim!(provider: "Provider C", currency: "USD", billed_cents: 300, paid_cents: 300)
    create_claim!(provider: "Provider B", currency: "USD", billed_cents: 200, paid_cents: 200)
    create_claim!(provider: "Provider A", currency: "USD", billed_cents: 100, paid_cents: 100)
    create_claim!(provider: "Provider B", currency: "JOD", billed_cents: 2_000, paid_cents: 2_000)
    create_claim!(provider: "Provider A", currency: "JOD", billed_cents: 1_000, paid_cents: 1_000)

    report = run_report
    provider_rows = CSV.parse(report.to_csv(group_by: :provider)).drop(1)
    summary_rows = CSV.parse(report.to_csv(group_by: :summary)).drop(1)

    assert_equal(
      [ [ "Provider A", "JOD" ], [ "Provider A", "USD" ], [ "Provider B", "JOD" ], [ "Provider B", "USD" ],
        [ "Provider C", "USD" ] ],
      provider_rows.map { |row| row.first(2) }
    )
    assert_equal [ %w[all JOD], %w[all USD] ], summary_rows.map { |row| row.first(2) }
  end

  test "quarter CSV rows are in quarter order" do
    create_rule!
    create_claim!(service_date: Date.new(2026, 11, 5), billed_cents: 400, paid_cents: 400)
    create_claim!(service_date: Date.new(2026, 5, 5), billed_cents: 200, paid_cents: 200)
    create_claim!(service_date: Date.new(2026, 8, 5), billed_cents: 300, paid_cents: 300)
    create_claim!(service_date: Date.new(2026, 2, 5), billed_cents: 100, paid_cents: 100)

    rows = CSV.parse(run_report(service_to: YEAR_END).to_csv(group_by: :quarter)).drop(1)

    assert_equal %w[2026-Q1 2026-Q2 2026-Q3 2026-Q4], rows.map(&:first)
    assert_equal %w[1.00 2.00 3.00 4.00], rows.map { |row| row[4] }
  end

  test "money cells are plain fixed-point decimals in the currency's minor unit" do
    create_rule!
    create_claim!(provider: "Provider A", currency: "USD", billed_cents: 123_456_789, paid_cents: 18_000)
    create_claim!(provider: "Provider B", currency: "USD", billed_cents: 5, paid_cents: 5)
    create_claim!(provider: "Provider C", currency: "JOD", billed_cents: 12_345, paid_cents: 12_345)

    rows = CSV.parse(run_report.to_csv(group_by: :provider)).drop(1)

    assert_equal(
      [
        [ "Provider A", "USD", "1", "1234567.89", "180.00", "90.00", "90.00" ],
        [ "Provider B", "USD", "1", "0.05", "0.05", "0.03", "0.02" ],
        [ "Provider C", "JOD", "1", "12.345", "12.345", "6.173", "6.172" ]
      ],
      rows
    )
  end

  test "negative amounts keep their sign and their leading zero" do
    create_rule!
    create_claim!(provider: "Provider A", billed_cents: -7, paid_cents: -7)

    report = run_report
    usd = report.summary.fetch("USD")
    rows = CSV.parse(report.to_csv(group_by: :summary)).drop(1)

    # Rational(-35_000, 10_000).round(half: :up) is -4; local takes the rest.
    assert_shares usd, state: -4, local: -3
    assert_equal [ %w[all USD 1 -0.07 -0.07 -0.04 -0.03] ], rows
  end

  test "undetermined shares are the literal cell could not determine, not 0" do
    seed_issue_scenario!(rule: false)
    report = run_report

    assert_equal(
      [ [ "all", "USD", "3", "180.00", "155.00", COULD_NOT_DETERMINE, COULD_NOT_DETERMINE ] ],
      CSV.parse(report.to_csv(group_by: :summary)).drop(1)
    )
    assert_equal(
      [
        [ "Provider A", "USD", "2", "130.00", "105.00", COULD_NOT_DETERMINE, COULD_NOT_DETERMINE ],
        [ "Provider B", "USD", "1", "50.00", "50.00", COULD_NOT_DETERMINE, COULD_NOT_DETERMINE ]
      ],
      CSV.parse(report.to_csv(group_by: :provider)).drop(1)
    )
    assert_equal(
      [
        [ "2026-Q1", "USD", "2", "150.00", "130.00", COULD_NOT_DETERMINE, COULD_NOT_DETERMINE ],
        [ "2026-Q2", "USD", "1", "30.00", "25.00", COULD_NOT_DETERMINE, COULD_NOT_DETERMINE ]
      ],
      CSV.parse(report.to_csv(group_by: :quarter)).drop(1)
    )
  end

  test "a missing paid amount is could not determine in the paid and share cells" do
    create_rule!
    create_claim!(provider: "Provider A", billed_cents: 10_000, paid_cents: 8_000)
    create_claim!(provider: "Provider B", billed_cents: 5_000, paid_cents: nil)

    report = run_report

    assert_equal(
      [ [ "all", "USD", "2", "150.00", COULD_NOT_DETERMINE, COULD_NOT_DETERMINE, COULD_NOT_DETERMINE ] ],
      CSV.parse(report.to_csv(group_by: :summary)).drop(1)
    )
    assert_equal(
      [
        [ "Provider A", "USD", "1", "100.00", "80.00", "40.00", "40.00" ],
        [ "Provider B", "USD", "1", "50.00", COULD_NOT_DETERMINE, COULD_NOT_DETERMINE, COULD_NOT_DETERMINE ]
      ],
      CSV.parse(report.to_csv(group_by: :provider)).drop(1)
    )
  end

  test "a missing billed amount is could not determine in the billed cell only" do
    create_rule!
    create_claim!(provider: "Provider A", billed_cents: nil, paid_cents: 8_000)

    rows = CSV.parse(run_report.to_csv(group_by: :summary)).drop(1)

    assert_equal [ [ "all", "USD", "1", COULD_NOT_DETERMINE, "80.00", "40.00", "40.00" ] ], rows
  end

  test "a group cell that could be read as a formula is prefixed with a single quote" do
    create_rule!
    risky = [ "=Provider C", "+Provider C", "-Provider C", "@Provider C", "\tProvider C", "\rProvider C" ]
    risky.each { |provider| create_claim!(provider: provider, billed_cents: 100, paid_cents: 100) }
    create_claim!(provider: "Provider A", billed_cents: 100, paid_cents: 100)

    report = run_report
    groups = CSV.parse(report.to_csv(group_by: :provider)).drop(1).map(&:first)

    expected = risky.map { |provider| "'#{provider}" } + [ "Provider A" ]
    assert_equal expected.sort, groups.sort
    # The report data itself keeps the stored identifier.
    assert_includes report.by_provider.keys, [ "=Provider C", "USD" ]
  end

  test "an ordinary group cell is not prefixed" do
    seed_issue_scenario!

    groups = CSV.parse(run_report.to_csv(group_by: :provider)).drop(1).map(&:first)

    assert_equal [ "Provider A", "Provider B" ], groups
  end

  test "an unknown group_by raises ArgumentError" do
    seed_issue_scenario!
    report = run_report

    [ :payer, :providers, :all, nil ].each do |group_by|
      assert_raises(ArgumentError, "group_by #{group_by.inspect}") { report.to_csv(group_by: group_by) }
    end
  end

  # --- Amendment: undated paid claims fail closed ------------------------------

  test "undated_paid_claim_count is 0 when every paid claim has a service date" do
    seed_issue_scenario!

    count = run_report.undated_paid_claim_count

    assert_kind_of Integer, count
    assert_equal 0, count
  end

  test "undated_paid_claim_count counts the tenant's paid claims without a service date" do
    seed_issue_scenario!
    create_undated_claim!(provider: "Provider A")
    create_undated_claim!(provider: "Provider B", currency: "JOD")

    count = run_report.undated_paid_claim_count

    assert_kind_of Integer, count
    assert_equal 2, count
  end

  test "another tenant's undated paid claims never count and never touch the report" do
    seed_issue_scenario!
    create_undated_claim!(tenant: OTHER_TENANT, provider: "Provider A")
    create_undated_claim!(tenant: OTHER_TENANT, provider: "Provider C", currency: "JOD")

    report = run_report

    assert_equal 0, report.undated_paid_claim_count
    assert_equal [ "USD" ], report.summary.keys
    usd = report.summary.fetch("USD")
    assert_equal 15_500, usd.paid_cents
    assert_shares usd, state: 7_750, local: 7_750
    assert_equal [ [ "Provider A", "USD" ], [ "Provider B", "USD" ] ], report.by_provider.keys.sort
    assert_equal 10_500, report.by_provider.fetch([ "Provider A", "USD" ]).paid_cents
  end

  test "undated claims in any status other than paid never count and never touch the report" do
    seed_issue_scenario!
    non_paid = Corvid::ClaimSubmission::STATUSES - [ "paid" ]
    non_paid.each { |status| create_undated_claim!(status: status, provider: "Provider A") }
    create_undated_claim!(status: non_paid.first, provider: "Provider C", currency: "JOD")

    report = run_report

    assert_equal 7, non_paid.size
    assert_equal 0, report.undated_paid_claim_count
    assert_equal [ "USD" ], report.summary.keys
    usd = report.summary.fetch("USD")
    assert_equal 18_000, usd.billed_cents
    assert_equal 15_500, usd.paid_cents
    assert_shares usd, state: 7_750, local: 7_750
    assert_equal true, usd.shares_determined?
    assert_equal [ [ "Provider A", "USD" ], [ "Provider B", "USD" ] ], report.by_provider.keys.sort
  end

  test "an undated paid claim makes its currency's summary undetermined, never a smaller total" do
    seed_issue_scenario!
    create_undated_claim!(provider: "Provider A", billed_cents: 4_000, paid_cents: 4_000)

    report = run_report
    usd = report.summary.fetch("USD")

    assert_equal 1, report.undated_paid_claim_count
    # Only the dated in-range claims are counted.
    assert_equal 3, usd.claim_count
    assert_missing_service_date usd
  end

  test "a currency with only an undated paid claim still has a summary entry" do
    seed_issue_scenario!
    create_undated_claim!(provider: "Provider A", currency: "JOD", billed_cents: 4_000, paid_cents: 4_000)

    report = run_report

    assert_equal %w[JOD USD], report.summary.keys.sort
    jod = report.summary.fetch("JOD")
    assert_equal 0, jod.claim_count
    assert_missing_service_date jod
    # The other currency is unaffected.
    usd = report.summary.fetch("USD")
    assert_equal 3, usd.claim_count
    assert_equal 18_000, usd.billed_cents
    assert_equal 15_500, usd.paid_cents
    assert_shares usd, state: 7_750, local: 7_750
    assert_equal true, usd.shares_determined?
    assert_nil usd.shares_reason
  end

  test "an undated paid claim alone is reported, not an empty report" do
    create_rule!
    create_undated_claim!(provider: "Provider B", billed_cents: 4_000, paid_cents: 4_000)

    report = run_report

    assert_equal 1, report.undated_paid_claim_count
    assert_equal [ "USD" ], report.summary.keys
    assert_equal 0, report.summary.fetch("USD").claim_count
    assert_missing_service_date report.summary.fetch("USD")
    assert_equal [ [ "Provider B", "USD" ] ], report.by_provider.keys
    assert_equal 0, report.by_provider.fetch([ "Provider B", "USD" ]).claim_count
    assert_missing_service_date report.by_provider.fetch([ "Provider B", "USD" ])
    assert_equal({}, report.by_quarter)
  end

  test "an undated paid claim makes only its own provider and currency undetermined" do
    create_rule!
    create_claim!(provider: "Provider A", currency: "USD", billed_cents: 10_000, paid_cents: 8_000)
    create_claim!(provider: "Provider B", currency: "USD", billed_cents: 5_000, paid_cents: 5_000)
    create_claim!(provider: "Provider B", currency: "JOD", billed_cents: 12_345, paid_cents: 10_000)
    create_claim!(provider: "Provider C", currency: "JOD", billed_cents: 2_000, paid_cents: 1_000)
    create_undated_claim!(provider: "Provider B", currency: "USD", billed_cents: 4_000, paid_cents: 4_000)
    create_undated_claim!(provider: "Provider C", currency: "USD", billed_cents: 600, paid_cents: 600)

    by_provider = run_report.by_provider

    assert_equal(
      [ [ "Provider A", "USD" ], [ "Provider B", "JOD" ], [ "Provider B", "USD" ],
        [ "Provider C", "JOD" ], [ "Provider C", "USD" ] ],
      by_provider.keys.sort
    )
    # Dated and undated claims of the same provider and currency.
    provider_b_usd = by_provider.fetch([ "Provider B", "USD" ])
    assert_equal 1, provider_b_usd.claim_count
    assert_missing_service_date provider_b_usd
    # Only an undated claim for this provider and currency.
    provider_c_usd = by_provider.fetch([ "Provider C", "USD" ])
    assert_equal 0, provider_c_usd.claim_count
    assert_missing_service_date provider_c_usd

    provider_a = by_provider.fetch([ "Provider A", "USD" ])
    assert_equal 1, provider_a.claim_count
    assert_equal 10_000, provider_a.billed_cents
    assert_equal 8_000, provider_a.paid_cents
    assert_shares provider_a, state: 4_000, local: 4_000
    assert_equal true, provider_a.shares_determined?
    assert_nil provider_a.shares_reason

    provider_b_jod = by_provider.fetch([ "Provider B", "JOD" ])
    assert_equal 12_345, provider_b_jod.billed_cents
    assert_equal 10_000, provider_b_jod.paid_cents
    assert_shares provider_b_jod, state: 5_000, local: 5_000
    assert_equal true, provider_b_jod.shares_determined?

    provider_c_jod = by_provider.fetch([ "Provider C", "JOD" ])
    assert_equal 1_000, provider_c_jod.paid_cents
    assert_shares provider_c_jod, state: 500, local: 500
    assert_equal true, provider_c_jod.shares_determined?
  end

  # Amendment round 3: this was "by_quarter is unchanged by undated paid
  # claims". An undated claim could belong to any quarter, so every quarter
  # of its currency now fails closed too.
  test "an undated paid claim makes every by_quarter entry of its currency undetermined" do
    seed_issue_scenario!
    create_claim!(provider: "Provider C", currency: "JOD", service_date: Date.new(2026, 5, 10),
                  billed_cents: 12_345, paid_cents: 10_000)
    create_undated_claim!(provider: "Provider A", billed_cents: 4_000, paid_cents: 4_000)

    report = run_report
    by_quarter = report.by_quarter

    assert_equal 1, report.undated_paid_claim_count
    # No entry is created for the undated claim itself: it has no quarter.
    assert_equal [ [ "2026-Q1", "USD" ], [ "2026-Q2", "JOD" ], [ "2026-Q2", "USD" ] ], by_quarter.keys.sort
    # Only the dated in-range claims are counted.
    assert_equal 2, by_quarter.fetch([ "2026-Q1", "USD" ]).claim_count
    assert_equal 1, by_quarter.fetch([ "2026-Q2", "USD" ]).claim_count
    assert_missing_service_date by_quarter.fetch([ "2026-Q1", "USD" ])
    assert_missing_service_date by_quarter.fetch([ "2026-Q2", "USD" ])
    # The other currency's quarter is unaffected.
    jod = by_quarter.fetch([ "2026-Q2", "JOD" ])
    assert_equal 1, jod.claim_count
    assert_equal 12_345, jod.billed_cents
    assert_equal 10_000, jod.paid_cents
    assert_shares jod, state: 5_000, local: 5_000
    assert_equal true, jod.shares_determined?
    assert_nil jod.shares_reason
  end

  test "an undated paid claim of another provider still makes every quarter of its currency undetermined" do
    seed_issue_scenario!
    create_undated_claim!(provider: "Provider C", billed_cents: 600, paid_cents: 600)

    by_quarter = run_report.by_quarter

    assert_equal [ [ "2026-Q1", "USD" ], [ "2026-Q2", "USD" ] ], by_quarter.keys.sort
    by_quarter.each_value { |totals| assert_missing_service_date totals }
  end

  test "an undated paid claim creates no by_quarter entry for a currency with no dated claim" do
    seed_issue_scenario!
    create_undated_claim!(provider: "Provider C", currency: "JOD", billed_cents: 600, paid_cents: 600)

    report = run_report

    assert_equal 1, report.undated_paid_claim_count
    assert_equal [ [ "2026-Q1", "USD" ], [ "2026-Q2", "USD" ] ], report.by_quarter.keys.sort
    # USD has no undated claim, so its quarters keep every amount.
    q1 = report.by_quarter.fetch([ "2026-Q1", "USD" ])
    assert_equal 2, q1.claim_count
    assert_equal 15_000, q1.billed_cents
    assert_equal 13_000, q1.paid_cents
    assert_shares q1, state: 6_500, local: 6_500
    assert_equal true, q1.shares_determined?
    assert_nil q1.shares_reason
    q2 = report.by_quarter.fetch([ "2026-Q2", "USD" ])
    assert_equal 3_000, q2.billed_cents
    assert_equal 2_500, q2.paid_cents
    assert_shares q2, state: 1_250, local: 1_250
  end

  test "with no share rule the rule reason wins over a missing service date in by_quarter" do
    seed_issue_scenario!(rule: false)
    create_claim!(provider: "Provider C", currency: "JOD", service_date: Date.new(2026, 5, 10),
                  billed_cents: 12_345, paid_cents: 10_000)
    create_undated_claim!(provider: "Provider A", billed_cents: 4_000, paid_cents: 4_000)

    by_quarter = run_report.by_quarter

    [ [ "2026-Q1", "USD" ], [ "2026-Q2", "USD" ] ].each do |key|
      totals = by_quarter.fetch(key)
      assert_nil totals.billed_cents, key.inspect
      assert_nil totals.paid_cents, key.inspect
      assert_nil totals.state_share_cents, key.inspect
      assert_nil totals.local_share_cents, key.inspect
      assert_equal false, totals.shares_determined?, key.inspect
      assert_equal :no_share_rule, totals.shares_reason, key.inspect
    end
    # A currency without an undated claim keeps its totals, as before.
    jod = by_quarter.fetch([ "2026-Q2", "JOD" ])
    assert_equal 12_345, jod.billed_cents
    assert_equal 10_000, jod.paid_cents
    assert_equal :no_share_rule, jod.shares_reason
  end

  test "a missing service date wins over a missing paid amount in by_quarter" do
    create_rule!
    create_claim!(provider: "Provider A", service_date: Date.new(2026, 2, 10), billed_cents: 10_000, paid_cents: nil)
    create_claim!(provider: "Provider A", service_date: Date.new(2026, 5, 10), billed_cents: 5_000, paid_cents: 5_000)
    create_undated_claim!(provider: "Provider B", billed_cents: 4_000, paid_cents: 4_000)

    by_quarter = run_report.by_quarter

    assert_missing_service_date by_quarter.fetch([ "2026-Q1", "USD" ])
    assert_missing_service_date by_quarter.fetch([ "2026-Q2", "USD" ])
  end

  test "with no share rule the rule reason wins over a missing service date" do
    seed_issue_scenario!(rule: false)
    create_undated_claim!(provider: "Provider A", billed_cents: 4_000, paid_cents: 4_000)

    report = run_report

    assert_equal 1, report.undated_paid_claim_count
    assert_equal :could_not_determine, report.shares_status
    assert_equal :no_share_rule, report.shares_reason
    [ report.summary.fetch("USD"), report.by_provider.fetch([ "Provider A", "USD" ]) ].each do |totals|
      assert_nil totals.billed_cents
      assert_nil totals.paid_cents
      assert_nil totals.state_share_cents
      assert_nil totals.local_share_cents
      assert_equal false, totals.shares_determined?
      assert_equal :no_share_rule, totals.shares_reason
    end
    # A group without an undated claim keeps its totals, as before.
    provider_b = report.by_provider.fetch([ "Provider B", "USD" ])
    assert_equal 5_000, provider_b.billed_cents
    assert_equal 5_000, provider_b.paid_cents
    assert_equal :no_share_rule, provider_b.shares_reason
  end

  test "a missing service date wins over a missing paid amount" do
    create_rule!
    create_claim!(provider: "Provider A", billed_cents: 10_000, paid_cents: nil)
    create_undated_claim!(provider: "Provider A", billed_cents: 4_000, paid_cents: 4_000)
    create_claim!(provider: "Provider B", billed_cents: 5_000, paid_cents: nil)

    report = run_report

    assert_equal 2, report.summary.fetch("USD").claim_count
    assert_missing_service_date report.summary.fetch("USD")
    assert_missing_service_date report.by_provider.fetch([ "Provider A", "USD" ])
    # No undated claim here: the missing paid amount is still the reason.
    provider_b = report.by_provider.fetch([ "Provider B", "USD" ])
    assert_equal 5_000, provider_b.billed_cents
    assert_nil provider_b.paid_cents
    assert_equal :missing_paid_amount, provider_b.shares_reason
  end

  test "an undated paid claim with no paid amount is a missing service date" do
    create_rule!
    create_claim!(provider: "Provider A", billed_cents: 10_000, paid_cents: 8_000)
    create_undated_claim!(provider: "Provider A", billed_cents: nil, paid_cents: nil)

    report = run_report

    assert_equal 1, report.undated_paid_claim_count
    assert_equal 1, report.summary.fetch("USD").claim_count
    assert_missing_service_date report.summary.fetch("USD")
    assert_missing_service_date report.by_provider.fetch([ "Provider A", "USD" ])
  end

  test "undated paid claims are could not determine in every money cell of their rows" do
    create_rule!
    create_claim!(provider: "Provider A", service_date: Date.new(2026, 2, 10), billed_cents: 10_000, paid_cents: 8_000)
    create_claim!(provider: "Provider B", service_date: Date.new(2026, 5, 10), billed_cents: 5_000, paid_cents: 5_000)
    create_undated_claim!(provider: "Provider B", billed_cents: 4_000, paid_cents: 4_000)
    create_undated_claim!(provider: "Provider C", currency: "JOD", billed_cents: 600, paid_cents: 600)

    report = run_report
    undetermined = [ COULD_NOT_DETERMINE ] * 4

    assert_equal(
      [ [ "all", "JOD", "0", *undetermined ], [ "all", "USD", "2", *undetermined ] ],
      CSV.parse(report.to_csv(group_by: :summary)).drop(1)
    )
    assert_equal(
      [
        [ "Provider A", "USD", "1", "100.00", "80.00", "40.00", "40.00" ],
        [ "Provider B", "USD", "1", *undetermined ],
        [ "Provider C", "JOD", "0", *undetermined ]
      ],
      CSV.parse(report.to_csv(group_by: :provider)).drop(1)
    )
    # Amendment round 3: the quarter rows of a currency with an undated paid
    # claim are undetermined too (they used to keep their amounts). JOD has
    # only an undated claim, so it has no quarter row.
    assert_equal(
      [ [ "2026-Q1", "USD", "1", *undetermined ], [ "2026-Q2", "USD", "1", *undetermined ] ],
      CSV.parse(report.to_csv(group_by: :quarter)).drop(1)
    )
  end

  test "quarter CSV rows of a currency without an undated paid claim keep their amounts" do
    create_rule!
    create_claim!(provider: "Provider A", service_date: Date.new(2026, 2, 10), billed_cents: 10_000, paid_cents: 8_000)
    create_claim!(provider: "Provider B", service_date: Date.new(2026, 5, 10), billed_cents: 5_000, paid_cents: 5_000)
    create_claim!(provider: "Provider C", currency: "JOD", service_date: Date.new(2026, 5, 10),
                  billed_cents: 12_345, paid_cents: 10_000)
    create_undated_claim!(provider: "Provider C", billed_cents: 600, paid_cents: 600)
    undetermined = [ COULD_NOT_DETERMINE ] * 4

    assert_equal(
      [
        [ "2026-Q1", "USD", "1", *undetermined ],
        [ "2026-Q2", "JOD", "1", "12.345", "10.000", "5.000", "5.000" ],
        [ "2026-Q2", "USD", "1", *undetermined ]
      ],
      CSV.parse(run_report.to_csv(group_by: :quarter)).drop(1)
    )
  end

  # --- Amendment round 3: undated paid claims, more coverage -------------------

  test "an undated paid claim is reported whatever the ambient tenant context" do
    create_rule!
    create_undated_claim!(provider: "Provider A", billed_cents: 4_000, paid_cents: 4_000)

    report = run_report(tenant: TENANT, ambient: OTHER_TENANT)

    assert_equal 1, report.undated_paid_claim_count
    assert_equal [ "USD" ], report.summary.keys
    assert_equal 0, report.summary.fetch("USD").claim_count
    assert_missing_service_date report.summary.fetch("USD")
    assert_equal [ [ "Provider A", "USD" ] ], report.by_provider.keys
    assert_missing_service_date report.by_provider.fetch([ "Provider A", "USD" ])
  end

  test "two undated paid claims sharing provider and currency are counted twice" do
    seed_issue_scenario!
    create_undated_claim!(provider: "Provider C", billed_cents: 4_000, paid_cents: 4_000)
    create_undated_claim!(provider: "Provider C", billed_cents: 4_000, paid_cents: 4_000)

    report = run_report

    assert_equal 2, report.undated_paid_claim_count
    provider_c = report.by_provider.fetch([ "Provider C", "USD" ])
    assert_equal 0, provider_c.claim_count
    assert_missing_service_date provider_c
    assert_equal 3, report.summary.fetch("USD").claim_count
  end

  # --- Amendment round 3: one consistent read of claims ------------------------

  test "dated and undated paid claims are read in a single claim query" do
    seed_issue_scenario!
    create_undated_claim!(provider: "Provider B", billed_cents: 4_000, paid_cents: 4_000)
    create_undated_claim!(provider: "Provider C", currency: "JOD", billed_cents: 600, paid_cents: 600)

    report = nil
    selects = claim_submission_selects { report = run_report }

    assert_equal 1, selects.size, "claim SELECT statements:\n#{selects.join("\n")}"
    # That one read saw both the dated and the undated claims.
    assert_equal 2, report.undated_paid_claim_count
    assert_equal 3, report.summary.fetch("USD").claim_count
    assert_equal [ [ "2026-Q1", "USD" ], [ "2026-Q2", "USD" ] ], report.by_quarter.keys.sort
  end

  test "a report with no undated paid claim still reads claims exactly once" do
    seed_issue_scenario!

    report = nil
    selects = claim_submission_selects { report = run_report }

    assert_equal 1, selects.size, "claim SELECT statements:\n#{selects.join("\n")}"
    assert_equal 15_500, report.summary.fetch("USD").paid_cents
  end

  test "exporting the report to CSV reads no claims again" do
    seed_issue_scenario!
    create_undated_claim!(provider: "Provider B", billed_cents: 4_000, paid_cents: 4_000)
    report = run_report

    selects = claim_submission_selects do
      %i[summary provider quarter].each { |group_by| report.to_csv(group_by: group_by) }
    end

    assert_equal [], selects
  end

  # --- Amendment round 3: range bounds are plain dates --------------------------

  test "a DateTime service_from raises ArgumentError" do
    assert_raises(ArgumentError) { run_report(service_from: DateTime.new(2026, 1, 1)) }
  end

  test "a DateTime service_to raises ArgumentError" do
    assert_raises(ArgumentError) { run_report(service_to: DateTime.new(2026, 6, 30)) }
  end

  test "a Time service_from or service_to raises ArgumentError" do
    assert_raises(ArgumentError) { run_report(service_from: Time.utc(2026, 1, 1)) }
    assert_raises(ArgumentError) { run_report(service_to: Time.utc(2026, 6, 30)) }
    assert_raises(ArgumentError) { run_report(service_from: Time.utc(2026, 1, 1), service_to: Time.utc(2026, 6, 30)) }
    assert_raises(ArgumentError) { run_report(service_from: Time.zone.local(2026, 1, 1)) }
    assert_raises(ArgumentError) { run_report(service_to: Time.zone.local(2026, 6, 30)) }
  end

  test "Date bounds are still accepted" do
    seed_issue_scenario!

    assert_equal 3, run_report(service_from: Date.new(2026, 1, 1), service_to: Date.new(2026, 6, 30))
                      .summary.fetch("USD").claim_count
  end

  # --- Amendment: identifier types ---------------------------------------------

  test "a tenant_identifier that is not a String raises ArgumentError" do
    seed_issue_scenario!
    create_claim!(tenant: OTHER_TENANT, billed_cents: 900, paid_cents: 900)

    [ [ TENANT, OTHER_TENANT ], [ TENANT ], ("tnt_a".."tnt_z"), TENANT.to_sym, 183 ].each do |tenant|
      assert_raises(ArgumentError, "tenant #{tenant.inspect}") { run_report(tenant: tenant) }
    end
  end

  test "a program_identifier that is not a String raises ArgumentError" do
    seed_issue_scenario!
    create_rule!(program: OTHER_PROGRAM, effective_on: Date.new(2025, 1, 1), effective_until: Date.new(2025, 12, 31))

    [ [ PROGRAM, OTHER_PROGRAM ], [ PROGRAM ], ("other_a".."state_z"), PROGRAM.to_sym, 183 ].each do |program|
      assert_raises(ArgumentError, "program #{program.inspect}") { run_report(program: program) }
    end
  end

  # --- Amendment: rule window boundaries ---------------------------------------

  test "a second rule starting exactly on service_to is ambiguous" do
    seed_issue_scenario!(rule: false)
    create_rule!(effective_on: Q1_START, effective_until: Q2_END)
    create_rule!(effective_on: Q2_END, effective_until: YEAR_END, state_bp: 6_000, local_bp: 4_000)

    report = run_report

    assert_undetermined_shares report, :ambiguous_share_rule
    assert_nil report.share_rule
    assert_equal 15_500, report.summary.fetch("USD").paid_cents
  end

  test "a second rule ending exactly on service_from is ambiguous" do
    seed_issue_scenario!(rule: false)
    create_rule!(effective_on: Q1_START, effective_until: Q2_END)
    create_rule!(effective_on: Date.new(2025, 1, 1), effective_until: Q1_START, state_bp: 6_000, local_bp: 4_000)

    report = run_report

    assert_undetermined_shares report, :ambiguous_share_rule
    assert_nil report.share_rule
    assert_equal 15_500, report.summary.fetch("USD").paid_cents
  end

  test "a second rule one day outside the range at either end is not ambiguous" do
    seed_issue_scenario!(rule: false)
    create_rule!(effective_on: Q1_START, effective_until: Q2_END)
    create_rule!(effective_on: Q2_END + 1, effective_until: YEAR_END, state_bp: 6_000, local_bp: 4_000)
    create_rule!(effective_on: Date.new(2025, 1, 1), effective_until: Q1_START - 1, state_bp: 6_000, local_bp: 4_000)

    report = run_report

    assert_equal :determined, report.shares_status
    assert_equal 5_000, report.share_rule.state_share_basis_points
    assert_equal 7_750, report.summary.fetch("USD").state_share_cents
  end

  # --- Amendment: CSV currencies -----------------------------------------------

  test "a zero-exponent currency is written as whole units with no decimal point" do
    create_rule!
    create_claim!(provider: "Provider A", currency: "JPY", billed_cents: 7, paid_cents: 7)
    create_claim!(provider: "Provider B", currency: "JPY", billed_cents: -5, paid_cents: -5)
    create_claim!(provider: "Provider C", currency: "JPY", billed_cents: 123_456, paid_cents: 1_000)

    rows = CSV.parse(run_report.to_csv(group_by: :provider)).drop(1)

    # Rational(7, 2) rounds half up to 4; Rational(-5, 2) rounds half up to -3.
    assert_equal(
      [
        [ "Provider A", "JPY", "1", "7", "7", "4", "3" ],
        [ "Provider B", "JPY", "1", "-5", "-5", "-3", "-2" ],
        [ "Provider C", "JPY", "1", "123456", "1000", "500", "500" ]
      ],
      rows
    )
    rows.each { |row| row.drop(3).each { |cell| refute_includes cell, "." } }
  end

  test "a currency whose minor unit is not a power of ten is never formatted as a decimal" do
    currency = Money::Currency.new("MRU")
    refute_equal 10**currency.exponent, currency.subunit_to_unit, "MRU must not be a decimal currency in the money gem"
    create_rule!
    create_claim!(provider: "Provider A", currency: "MRU", billed_cents: 7, paid_cents: 7)
    create_claim!(provider: "Provider B", currency: "USD", billed_cents: 5_000, paid_cents: 5_000)

    report = run_report
    undetermined = [ COULD_NOT_DETERMINE ] * 4

    assert_equal(
      [ [ "all", "MRU", "1", *undetermined ], [ "all", "USD", "1", "50.00", "50.00", "25.00", "25.00" ] ],
      CSV.parse(report.to_csv(group_by: :summary)).drop(1)
    )
    assert_equal(
      [
        [ "Provider A", "MRU", "1", *undetermined ],
        [ "Provider B", "USD", "1", "50.00", "50.00", "25.00", "25.00" ]
      ],
      CSV.parse(report.to_csv(group_by: :provider)).drop(1)
    )
    assert_equal(
      [ [ "2026-Q1", "MRU", "1", *undetermined ], [ "2026-Q1", "USD", "1", "50.00", "50.00", "25.00", "25.00" ] ],
      CSV.parse(report.to_csv(group_by: :quarter)).drop(1)
    )
    # The stored minor units are still restated in the report itself.
    assert_equal 7, report.summary.fetch("MRU").paid_cents
  end

  test "an unknown currency is could not determine in every money cell and does not raise" do
    create_rule!
    create_claim!(provider: "Provider B", billed_cents: 5_000, paid_cents: 5_000)
    # The model only accepts known ISO currencies; force an unknown stored code.
    unknown = create_claim!(provider: "Provider A", billed_cents: 700, paid_cents: 700)
    unknown.update_columns(currency_iso: "ZZZ")
    assert_raises(Money::Currency::UnknownCurrency) { Money::Currency.new("ZZZ") }

    report = run_report
    undetermined = [ COULD_NOT_DETERMINE ] * 4
    usd = [ "50.00", "50.00", "25.00", "25.00" ]

    assert_equal(
      [ [ "all", "USD", "1", *usd ], [ "all", "ZZZ", "1", *undetermined ] ],
      CSV.parse(report.to_csv(group_by: :summary)).drop(1)
    )
    assert_equal(
      [ [ "Provider A", "ZZZ", "1", *undetermined ], [ "Provider B", "USD", "1", *usd ] ],
      CSV.parse(report.to_csv(group_by: :provider)).drop(1)
    )
    assert_equal(
      [ [ "2026-Q1", "USD", "1", *usd ], [ "2026-Q1", "ZZZ", "1", *undetermined ] ],
      CSV.parse(report.to_csv(group_by: :quarter)).drop(1)
    )
    # The stored minor units are still restated in the report itself.
    assert_equal 700, report.summary.fetch("ZZZ").paid_cents
  end

  test "a currency cell that could be read as a formula is prefixed with a single quote" do
    create_rule!
    create_claim!(provider: "Provider A", billed_cents: 5_000, paid_cents: 5_000)
    # The model only accepts known ISO currencies; force a stored value that
    # starts with a formula character past the validation.
    risky = create_claim!(provider: "Provider B", billed_cents: 100, paid_cents: 100)
    risky.update_columns(currency_iso: "=AB")
    assert_equal "=AB", Corvid::ClaimSubmission.unscoped.find(risky.id).currency_iso

    report = run_report

    assert_includes report.summary.keys, "=AB"
    %i[summary provider quarter].each do |group_by|
      currencies = CSV.parse(report.to_csv(group_by: group_by)).drop(1).map { |row| row[1] }

      assert_equal [ "'=AB", "USD" ], currencies.sort, "group_by #{group_by}"
    end
  end

  test "an ordinary currency cell is not prefixed" do
    seed_issue_scenario!

    currencies = CSV.parse(run_report.to_csv(group_by: :provider)).drop(1).map { |row| row[1] }

    assert_equal %w[USD USD], currencies
  end

  # --- Read-only -------------------------------------------------------------

  test "running and exporting the report writes nothing" do
    seed_issue_scenario!
    create_claim!(provider: "Provider C", billed_cents: 4_000, paid_cents: nil)
    create_claim!(tenant: OTHER_TENANT, billed_cents: 900, paid_cents: 900)
    before = stored_state

    report = run_report
    %i[summary provider quarter].each { |group_by| report.to_csv(group_by: group_by) }
    run_report(ambient: OTHER_TENANT)

    assert_equal before, stored_state
  end

  private

  # The issue's Background: three paid claims and a 50 / 50 rule for 2026.
  def seed_issue_scenario!(rule: true)
    create_rule! if rule
    create_claim!(provider: "Provider A", service_date: Date.new(2026, 2, 10), billed_cents: 10_000, paid_cents: 8_000)
    create_claim!(provider: "Provider B", service_date: Date.new(2026, 3, 31), billed_cents: 5_000, paid_cents: 5_000)
    create_claim!(provider: "Provider A", service_date: Date.new(2026, 4, 1), billed_cents: 3_000, paid_cents: 2_500)
  end

  def create_rule!(tenant: TENANT, program: PROGRAM, state_bp: 5_000, local_bp: 5_000,
                   effective_on: Q1_START, effective_until: YEAR_END)
    with_tenant(tenant) do
      Corvid::ProgramShareRule.create!(
        tenant_identifier: tenant,
        program_identifier: program,
        state_share_basis_points: state_bp,
        local_share_basis_points: local_bp,
        effective_on: effective_on,
        effective_until: effective_until
      )
    end
  end

  def create_claim!(tenant: TENANT, provider: "Provider A", status: "paid", currency: "USD",
                    service_date: Date.new(2026, 2, 10), paid_date: nil,
                    billed_cents: 1_000, paid_cents: 1_000, state_share_cents: nil, county_share_cents: nil)
    @claim_sequence += 1
    with_tenant(tenant) do
      Corvid::ClaimSubmission.create!(
        tenant_identifier: tenant,
        facility_identifier: FACILITY,
        patient_identifier: "pt_example_#{@claim_sequence}",
        claim_identifier: "CLM_EXAMPLE_#{@claim_sequence}",
        claim_type: "professional",
        status: status,
        billed_amount_cents: billed_cents,
        paid_amount_cents: paid_cents,
        state_share_cents: state_share_cents,
        county_share_cents: county_share_cents,
        service_date: service_date,
        paid_date: paid_date || service_date,
        provider_identifier: provider,
        submitted_at: Time.utc(2026, 1, 1, 12),
        currency_iso: currency
      )
    end
  end

  def run_report(tenant: TENANT, program: PROGRAM, service_from: Q1_START, service_to: Q2_END, ambient: TENANT)
    with_tenant(ambient) do
      Corvid::ProgramReimbursementReportService.call(
        tenant_identifier: tenant,
        program_identifier: program,
        service_from: service_from,
        service_to: service_to
      )
    end
  end

  def all_totals(report)
    report.summary.values + report.by_provider.values + report.by_quarter.values
  end

  def assert_shares(totals, state:, local:)
    assert_equal state, totals.state_share_cents, "state share"
    assert_equal local, totals.local_share_cents, "local share"
  end

  def assert_shares_sum_to_paid(report)
    totals = all_totals(report)
    refute_empty totals
    totals.each do |entry|
      assert_equal entry.paid_cents, entry.state_share_cents + entry.local_share_cents
    end
  end

  # Shares are nil (never 0, never a default split) at every level, with the
  # rule-level reason, and the totals are still present.
  def assert_undetermined_shares(report, reason)
    assert_equal :could_not_determine, report.shares_status
    assert_equal reason, report.shares_reason
    totals = all_totals(report)
    refute_empty totals
    totals.each do |entry|
      assert_nil entry.state_share_cents
      assert_nil entry.local_share_cents
      assert_equal false, entry.shares_determined?
      assert_equal reason, entry.shares_reason
      assert_kind_of Integer, entry.claim_count
      assert_kind_of Integer, entry.billed_cents
      assert_kind_of Integer, entry.paid_cents
    end
  end

  def stored_state
    {
      claims: Corvid::ClaimSubmission.unscoped.order(:id).pluck(:id, :updated_at, :paid_amount_cents, :status),
      rules: Corvid::ProgramShareRule.unscoped.order(:id).pluck(:id, :updated_at, :state_share_basis_points)
    }
  end

  # The SELECT statements against corvid_claim_submissions issued by the block.
  # Schema and transaction statements, and other tables, are ignored.
  def claim_submission_selects(&block)
    statements = []
    subscriber = lambda do |_name, _started, _finished, _id, payload|
      next if %w[SCHEMA TRANSACTION].include?(payload[:name])

      sql = payload[:sql].to_s
      statements << sql if sql.match?(/\A\s*SELECT\b/i) && sql.include?("corvid_claim_submissions")
    end
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record", &block)
    statements
  end

  # A claim of the tenant with no service date: it cannot be placed in or out
  # of any range.
  def create_undated_claim!(**attributes)
    create_claim!(service_date: nil, paid_date: Date.new(2026, 2, 10), **attributes)
  end

  # Every amount is nil (never 0, never the dated claims' subtotal).
  def assert_missing_service_date(totals)
    assert_nil totals.billed_cents, "billed"
    assert_nil totals.paid_cents, "paid"
    assert_nil totals.state_share_cents, "state share"
    assert_nil totals.local_share_cents, "local share"
    assert_equal false, totals.shares_determined?
    assert_equal :missing_service_date, totals.shares_reason
  end
end
