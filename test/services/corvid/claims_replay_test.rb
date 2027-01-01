# frozen_string_literal: true

require "test_helper"
require "csv"
require "json"
require "digest"

# Spec for Corvid::Claims::Replay (issue #1255). Implementation is absent;
# failures here should be NameError/uninitialized constant only.
class Corvid::ClaimsReplayTest < ActiveSupport::TestCase
  TENANT = "tnt_example"
  OTHER_TENANT = "tnt_other_example"
  LOCALITY = "02"
  SERVICE_DATE = Date.new(2001, 3, 17)
  FY2001 = 2001
  CMS_RELEASE = "cms_pfs_fy2001_example"
  DEFAULT_VENDOR_CCN = "990001"
  CAH_UNRELATED_CCN = "991399"
  CAH_REPLAY_CCN = "991001"
  CAH_DEFECT_CCN = "451399"
  CAH_NPI_ONLY = "1888888881"
  NPI_VENDOR_CROSSWALK = "1999999984"
  NON_CAH_CCN_CROSSWALK = "452301"
  CAH_MISSING_VENDOR = "CAH status unknown: missing vendor_id"
  CAH_MISSING_REGISTRY = "CAH status unknown: missing CAH registry"
  CAH_MISSING_VENDOR_NPI_CCN = "CAH status unknown: missing CCN for vendor NPI"
  CAH_MISSING_LISTING_NPI_CCN = "CAH status unknown: missing CCN for an NPI-only CAH listing"
  CAH_BAD_LISTING_CCN = "CAH status unknown: CAH listing CCN is not a CCN"
  CAH_BAD_VENDOR_SHAPE = "CAH status unknown: vendor_id is not a CCN or NPI"
  CAH_CLAIM_CCN = "051399"
  CAH_MALFORMED_LISTING_CCN = "51399"

  FORBIDDEN_ROW_KEYS = %i[
    patient_dfn vendor_id vendor_name procedure_code service_date
  ].freeze

  PAYMENT_TABLES = %w[
    corvid_prc_obligations
    corvid_prc_payments
    corvid_prc_overpayment_analyses
    corvid_payments
    corvid_billing_transactions
  ].freeze

  setup do
    Corvid::PrcProcedureDictionary.reset!
    Corvid::PrcFacilityDictionary.reset!
    Corvid::FeeScheduleEntry.delete_all
    seed_pfs_99213_at_120(release: CMS_RELEASE, effective_date: SERVICE_DATE)
    seed_unrelated_cah_registry!
  end

  teardown do
    Corvid::Claims::Check.reset! if defined?(Corvid::Claims::Check)
    Corvid::PrcProcedureDictionary.reset!
    Corvid::PrcFacilityDictionary.reset!
    Corvid::IppsDrgWeight.delete_all
    Corvid::IppsHospitalRate.delete_all
    Corvid::OppsApcWeight.delete_all
    Corvid::OppsConversionFactor.delete_all
    Corvid::AscHcpcsRate.delete_all
    Corvid::AscConversionFactor.delete_all
    Corvid::AscFacility.unscoped.delete_all
    Corvid::CahFacility.unscoped.delete_all
    Corvid::NpiCcnCrosswalk.delete_all
  end

  # -- Argument validation ----------------------------------------------------

  test "run requires fiscal_year or an inclusive from/to pair" do
    seed_single_replay_fixture!

    assert_raises(ArgumentError) { run_replay(tenant: TENANT) }
    assert_raises(ArgumentError) { run_replay(tenant: TENANT, fiscal_year: FY2001, from: SERVICE_DATE) }
    assert_raises(ArgumentError) { run_replay(tenant: TENANT, from: SERVICE_DATE) }
    assert_raises(ArgumentError) { run_replay(tenant: TENANT, to: SERVICE_DATE) }
    assert_raises(ArgumentError) do
      run_replay(tenant: TENANT, from: SERVICE_DATE + 1, to: SERVICE_DATE)
    end
    assert_raises(ArgumentError) { run_replay(tenant: "   ") }
    assert_raises(ArgumentError) { run_replay(tenant: nil, fiscal_year: FY2001) }
  end

  test "run accepts fiscal_year alone" do
    seed_single_replay_fixture!
    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    assert report.summary[:replay]
    assert_equal 1, report.summary[:claims_replayed]
  end

  test "run accepts inclusive from and to without fiscal_year" do
    seed_single_replay_fixture!
    report = run_replay(
      tenant: TENANT,
      from: Date.new(2000, 10, 1),
      to: Date.new(2001, 9, 30)
    )
    assert_equal 1, report.summary[:claims_replayed]
  end

  # -- Issue scenarios (OB-0001 .. OB-0003) -----------------------------------

  test "OB-0001 paid above clear PFS allowed shows difference and cites release" do
    seed_obligation_with_payment(
      obligation_id: "OB-0001",
      paid_cents: 18_000,
      payment_id: "PMT-OB-0001"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-0001")

    assert row[:replay]
    assert_equal "OB-0001", row[:obligation_id]
    assert_equal "USD", row[:currency]
    assert_equal "180.00", row[:paid]
    assert_nil row[:paid_unavailable_reason]
    assert_equal "120.00", row[:allowed]
    assert_nil row[:allowed_unavailable_reason]
    assert_equal "60.00", row[:difference]
    assert_equal "real", row[:rate_source]
    assert_equal "clear", row[:recovery_confidence]
    assert_equal CMS_RELEASE, row[:rate_source_release]
    assert_pricing_check(row, status: "hold", reason: "paid_above_allowed")

    assert_equal 1, report.summary[:claims_with_difference]
    assert_equal({ "USD" => "180.00" }, report.summary[:total_paid])
    assert_equal({ "USD" => "120.00" }, report.summary[:total_allowed])
    assert_equal 0, report.summary[:not_priced]
    refute row_includes_forbidden_keys?(row)
  end

  test "no FeeScheduleEntry for 99213 yields no rate for year" do
    Corvid::FeeScheduleEntry.delete_all

    seed_obligation_with_payment(
      obligation_id: "OB-NO-ENTRY",
      paid_cents: 18_000,
      payment_id: "PMT-NO-ENTRY"
    )

    row = row_for(run_replay(tenant: TENANT, fiscal_year: FY2001), "OB-NO-ENTRY")
    assert_nil row[:allowed]
    assert_equal "no rate for year", row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "no rate for year"
    )
  end

  test "OB-0002 procedure with no rate for service calendar year is not priced" do
    Corvid::FeeScheduleEntry.delete_all
    seed_pfs_99213_at_120(release: CMS_RELEASE, effective_date: Date.new(2000, 1, 1))

    seed_obligation_with_payment(
      obligation_id: "OB-0002",
      paid_cents: 18_000,
      payment_id: "PMT-OB-0002"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-0002")

    assert_nil row[:allowed]
    assert_equal "no rate for year", row[:allowed_unavailable_reason]
    assert_nil row[:difference]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "no rate for year"
    )

    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
    refute report.summary[:total_allowed].key?("USD")
  end

  test "OB-0003 inpatient stay with stub-only IPPS is not adjudication-grade" do
    seed_obligation_with_payment(
      obligation_id: "OB-0003",
      procedure: "HIP_REPLACE_THR",
      paid_cents: 4_200_000,
      payment_id: "PMT-OB-0003"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-0003")

    assert_nil row[:allowed]
    assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "pricing not adjudication-grade"
    )
    assert_equal 1, report.summary[:not_priced]
  end

  test "clear real IPPS is not reported as allowed and does not add to total_allowed" do
    seed_real_ipps_hip(release: "cms_fy2001_ipps_example")
    seed_obligation_with_payment(
      obligation_id: "OB-IPPS-REAL",
      procedure: "HIP_REPLACE_THR",
      paid_cents: 4_200_000,
      payment_id: "PMT-IPPS-REAL"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-IPPS-REAL")

    assert_non_pfs_clear_real_not_adjudication_grade(row, report: report)
    assert_equal "cms_fy2001_ipps_example", row[:rate_source_release]
  end

  test "clear real OPPS is not reported as allowed and does not add to total_allowed" do
    seed_real_opps(release: "cms_cy2001_opps_example")
    seed_obligation_with_payment(
      obligation_id: "OB-OPPS-REAL",
      procedure: "OUTPATIENT_REPLAY_SPEC",
      paid_cents: 500_000,
      payment_id: "PMT-OPPS-REAL"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-OPPS-REAL")

    assert_non_pfs_clear_real_not_adjudication_grade(row, report: report)
    assert_equal "cms_cy2001_opps_example", row[:rate_source_release]
  end

  test "clear real ASC is not reported as allowed and does not add to total_allowed" do
    vendor_id = "13G001"
    seed_real_asc(vendor_id: vendor_id, release: "cms_asc_2001_example")
    seed_obligation_with_payment(
      obligation_id: "OB-ASC-REAL",
      procedure: "OUTPATIENT_REPLAY_SPEC",
      vendor_id: vendor_id,
      paid_cents: 100_000,
      payment_id: "PMT-ASC-REAL"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-ASC-REAL")

    assert_non_pfs_clear_real_not_adjudication_grade(row, report: report)
    assert_equal "cms_asc_2001_example", row[:rate_source_release]
  end

  test "CAH vendor on service date is not adjudication-grade for replay allowed" do
    Corvid::CahFacility.create!(
      ccn: CAH_REPLAY_CCN, facility_name: "Synthetic CAH",
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH",
      vendor_id: CAH_REPLAY_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH")

    assert_nil row[:allowed]
    assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
    assert_equal "real", row[:rate_source]
    assert_equal "clear", row[:recovery_confidence]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "pricing not adjudication-grade"
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  [ nil, "" ].each do |blank_vendor|
    test "vendor_id #{blank_vendor.inspect} yields CAH status unknown and is not priced" do
      seed_obligation_with_payment(
        obligation_id: "OB-CAH-VENDOR-#{blank_vendor.nil? ? 'NIL' : 'EMPTY'}",
        vendor_id: blank_vendor,
        paid_cents: 18_000,
        payment_id: "PMT-CAH-VENDOR-#{blank_vendor.nil? ? 'NIL' : 'EMPTY'}"
      )

      report = run_replay(tenant: TENANT, fiscal_year: FY2001)
      obligation_id = blank_vendor.nil? ? "OB-CAH-VENDOR-NIL" : "OB-CAH-VENDOR-EMPTY"
      row = row_for(report, obligation_id)

      assert_nil row[:allowed]
      assert_equal CAH_MISSING_VENDOR, row[:allowed_unavailable_reason]
      assert_pricing_check(
        row,
        status: "could_not_determine",
        missing: CAH_MISSING_VENDOR
      )
      assert_equal 1, report.summary[:not_priced]
      assert_equal({}, report.summary[:total_allowed])
    end
  end

  test "empty CAH registry yields CAH status unknown and is not priced" do
    Corvid::CahFacility.unscoped.delete_all

    seed_obligation_with_payment(
      obligation_id: "OB-CAH-EMPTY-REG",
      paid_cents: 18_000,
      payment_id: "PMT-CAH-EMPTY-REG"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-EMPTY-REG")

    assert_nil row[:allowed]
    assert_equal CAH_MISSING_REGISTRY, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_MISSING_REGISTRY
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "vendor_id with neither CCN nor NPI shape and no direct CAH listing is not priced" do
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-BAD-SHAPE",
      vendor_id: "BADSHAPE",
      paid_cents: 18_000,
      payment_id: "PMT-CAH-BAD-SHAPE"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-BAD-SHAPE")

    assert_nil row[:allowed]
    assert_equal CAH_BAD_VENDOR_SHAPE, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_BAD_VENDOR_SHAPE
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "vendor_id with surrounding whitespace matching a CAH row is not adjudication-grade" do
    Corvid::CahFacility.create!(
      ccn: CAH_REPLAY_CCN, facility_name: "Synthetic CAH",
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-WS",
      vendor_id: " #{CAH_REPLAY_CCN} ",
      paid_cents: 18_000,
      payment_id: "PMT-CAH-WS"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-WS")

    assert_nil row[:allowed]
    assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "pricing not adjudication-grade"
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "ten-digit NPI vendor_id with no crosswalk mapping yields CAH status unknown and is not priced" do
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-NPI-NO-XW",
      vendor_id: NPI_VENDOR_CROSSWALK,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-NPI-NO-XW"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-NPI-NO-XW")

    assert_nil row[:allowed]
    assert_equal CAH_MISSING_VENDOR_NPI_CCN, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_MISSING_VENDOR_NPI_CCN
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
    refute report.summary[:total_allowed].key?("USD")
  end

  test "ten-digit NPI vendor_id crosswalk to non-CAH CCN is priced as usual" do
    Corvid::NpiCcnCrosswalk.create!(
      npi: NPI_VENDOR_CROSSWALK, ccn: NON_CAH_CCN_CROSSWALK,
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-NPI-NON-CAH",
      vendor_id: NPI_VENDOR_CROSSWALK,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-NPI-NON-CAH"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-NPI-NON-CAH")

    assert_equal "120.00", row[:allowed]
    assert_nil row[:allowed_unavailable_reason]
    assert_equal "60.00", row[:difference]
    assert_pricing_check(row, status: "hold", reason: "paid_above_allowed")
    assert_equal 0, report.summary[:not_priced]
    assert_equal({ "USD" => "120.00" }, report.summary[:total_allowed])
  end

  test "ten-digit NPI vendor_id crosswalk to CAH CCN is not adjudication-grade" do
    Corvid::NpiCcnCrosswalk.create!(
      npi: NPI_VENDOR_CROSSWALK, ccn: CAH_UNRELATED_CCN,
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-NPI-CAH",
      vendor_id: NPI_VENDOR_CROSSWALK,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-NPI-CAH"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-NPI-CAH")

    assert_nil row[:allowed]
    assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "pricing not adjudication-grade"
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
    refute report.summary[:total_allowed].key?("USD")
  end

  test "CCN claim matches NPI-only CAH listing through crosswalk and is not priced" do
    Corvid::CahFacility.create!(
      npi: CAH_NPI_ONLY, facility_name: "Synthetic NPI-only CAH",
      effective_date: Date.new(2000, 1, 1)
    )
    Corvid::NpiCcnCrosswalk.create!(
      npi: CAH_NPI_ONLY, ccn: CAH_DEFECT_CCN,
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-CCN-VIA-NPI-LISTING",
      vendor_id: CAH_DEFECT_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-CCN-VIA-NPI-LISTING"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-CCN-VIA-NPI-LISTING")

    assert_nil row[:allowed]
    assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "pricing not adjudication-grade"
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
    refute report.summary[:total_allowed].key?("USD")
  end

  test "claim NPI and distinct NPI-only CAH listing sharing a crosswalk CCN is not adjudication-grade" do
    Corvid::CahFacility.create!(
      npi: CAH_NPI_ONLY, facility_name: "Synthetic NPI-only CAH",
      effective_date: Date.new(2000, 1, 1)
    )
    Corvid::NpiCcnCrosswalk.create!(
      npi: CAH_NPI_ONLY, ccn: CAH_DEFECT_CCN,
      effective_date: Date.new(2000, 1, 1)
    )
    Corvid::NpiCcnCrosswalk.create!(
      npi: NPI_VENDOR_CROSSWALK, ccn: CAH_DEFECT_CCN,
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-NPI-PEER-CCN",
      vendor_id: NPI_VENDOR_CROSSWALK,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-NPI-PEER-CCN"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-NPI-PEER-CCN")

    assert_nil row[:allowed]
    assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "pricing not adjudication-grade"
    )
    assert_equal 1, report.summary[:not_priced]
  end

  test "NPI-only CAH listing without crosswalk CCN blocks pricing for unrelated CCN claim" do
    Corvid::CahFacility.create!(
      npi: "1666666661", facility_name: "Synthetic NPI-only CAH without crosswalk",
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-LISTING-NO-XW",
      vendor_id: DEFAULT_VENDOR_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-LISTING-NO-XW"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-LISTING-NO-XW")

    assert_nil row[:allowed]
    assert_equal CAH_MISSING_LISTING_NPI_CCN, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_MISSING_LISTING_NPI_CCN
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "NPI-only CAH listing crosswalk to non-CAH CCN does not block pricing" do
    Corvid::CahFacility.create!(
      npi: "1555555552", facility_name: "Synthetic NPI-only CAH mapped elsewhere",
      effective_date: Date.new(2000, 1, 1)
    )
    Corvid::NpiCcnCrosswalk.create!(
      npi: "1555555552", ccn: NON_CAH_CCN_CROSSWALK,
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-LISTING-OTHER-CCN",
      vendor_id: DEFAULT_VENDOR_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-LISTING-OTHER-CCN"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-LISTING-OTHER-CCN")

    assert_equal "120.00", row[:allowed]
    assert_nil row[:allowed_unavailable_reason]
    assert_pricing_check(row, status: "hold", reason: "paid_above_allowed")
    assert_equal 0, report.summary[:not_priced]
  end

  test "CAH listing ended before service date neither matches nor blocks pricing" do
    Corvid::CahFacility.create!(
      ccn: "991888", facility_name: "Expired synthetic CAH",
      effective_date: Date.new(1999, 1, 1), end_date: Date.new(2000, 12, 31)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-ENDED-LISTING",
      vendor_id: "991888",
      paid_cents: 18_000,
      payment_id: "PMT-CAH-ENDED-LISTING"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-ENDED-LISTING")

    assert_equal "120.00", row[:allowed]
    assert_nil row[:allowed_unavailable_reason]
    assert_pricing_check(row, status: "hold", reason: "paid_above_allowed")
  end

  test "CAH listing not yet effective on service date neither matches nor blocks pricing" do
    Corvid::CahFacility.create!(
      ccn: "991777", facility_name: "Future synthetic CAH",
      effective_date: Date.new(2002, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-FUTURE-LISTING",
      vendor_id: "991777",
      paid_cents: 18_000,
      payment_id: "PMT-CAH-FUTURE-LISTING"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-FUTURE-LISTING")

    assert_equal "120.00", row[:allowed]
    assert_nil row[:allowed_unavailable_reason]
    assert_pricing_check(row, status: "hold", reason: "paid_above_allowed")
  end

  test "superseded NPI crosswalk snapshot does not route claim NPI to an older CAH CCN" do
    Corvid::NpiCcnCrosswalk.create!(
      npi: NPI_VENDOR_CROSSWALK, ccn: CAH_UNRELATED_CCN,
      effective_date: Date.new(2000, 1, 1), source_release: "nppes_2000_q4"
    )
    Corvid::NpiCcnCrosswalk.create!(
      npi: NPI_VENDOR_CROSSWALK, ccn: NON_CAH_CCN_CROSSWALK,
      effective_date: Date.new(2000, 1, 1), source_release: "nppes_2001_q1"
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-STALE-XW",
      vendor_id: NPI_VENDOR_CROSSWALK,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-STALE-XW"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-STALE-XW")

    assert_equal "120.00", row[:allowed]
    assert_nil row[:allowed_unavailable_reason]
    assert_pricing_check(row, status: "hold", reason: "paid_above_allowed")
  end

  test "CCN identifiers compare ignoring letter case between registry and claim" do
    Corvid::CahFacility.create!(
      ccn: "13f999", facility_name: "Synthetic letter CAH",
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-CCN-CASE",
      vendor_id: "13F999",
      paid_cents: 18_000,
      payment_id: "PMT-CAH-CCN-CASE"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-CCN-CASE")

    assert_nil row[:allowed]
    assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "pricing not adjudication-grade"
    )
  end

  test "crosswalk row outside service date does not satisfy NPI claim CCN lookup" do
    Corvid::NpiCcnCrosswalk.create!(
      npi: NPI_VENDOR_CROSSWALK, ccn: NON_CAH_CCN_CROSSWALK,
      effective_date: Date.new(2000, 1, 1), end_date: Date.new(2000, 12, 31)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-XW-EXPIRED",
      vendor_id: NPI_VENDOR_CROSSWALK,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-XW-EXPIRED"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-XW-EXPIRED")

    assert_nil row[:allowed]
    assert_equal CAH_MISSING_VENDOR_NPI_CCN, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_MISSING_VENDOR_NPI_CCN
    )
  end

  test "in-effect CAH listing CCN with lost leading zero blocks pricing for unrelated claim" do
    Corvid::CahFacility.create!(
      ccn: CAH_MALFORMED_LISTING_CCN, facility_name: "Synthetic malformed listing CCN",
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-LISTING-LOST-ZERO",
      vendor_id: CAH_CLAIM_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-LISTING-LOST-ZERO"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-LISTING-LOST-ZERO")

    assert_nil row[:allowed]
    assert_equal CAH_BAD_LISTING_CCN, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_BAD_LISTING_CCN
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "in-effect CAH listing CCN with hyphen blocks pricing for unrelated claim" do
    Corvid::CahFacility.create!(
      ccn: "05-1399", facility_name: "Synthetic hyphenated listing CCN",
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-LISTING-HYPHEN",
      vendor_id: CAH_CLAIM_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-LISTING-HYPHEN"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-LISTING-HYPHEN")

    assert_nil row[:allowed]
    assert_equal CAH_BAD_LISTING_CCN, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_BAD_LISTING_CCN
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "in-effect CAH listing with non-CCN-shaped CCN and NPI without crosswalk blocks pricing" do
    Corvid::CahFacility.create!(
      ccn: "05 1399", npi: CAH_NPI_ONLY,
      facility_name: "Synthetic spaced listing CCN without crosswalk",
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-LISTING-SPACE-NO-XW",
      vendor_id: CAH_CLAIM_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-LISTING-SPACE-NO-XW"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-LISTING-SPACE-NO-XW")

    assert_nil row[:allowed]
    assert_equal CAH_BAD_LISTING_CCN, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_BAD_LISTING_CCN
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "NPI-only CAH listing whose crosswalk CCN is not CCN-shaped blocks pricing" do
    Corvid::CahFacility.create!(
      npi: "1777777770", facility_name: "Synthetic NPI-only CAH bad crosswalk CCN",
      effective_date: Date.new(2000, 1, 1)
    )
    Corvid::NpiCcnCrosswalk.create!(
      npi: "1777777770", ccn: CAH_MALFORMED_LISTING_CCN,
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-LISTING-BAD-XW-CCN",
      vendor_id: DEFAULT_VENDOR_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-LISTING-BAD-XW-CCN"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-LISTING-BAD-XW-CCN")

    assert_nil row[:allowed]
    assert_equal CAH_MISSING_LISTING_NPI_CCN, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_MISSING_LISTING_NPI_CCN
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "junk listing CCN with well-shaped NPI crosswalk does not block unrelated CCN claim" do
    Corvid::CahFacility.create!(
      ccn: "junk", npi: CAH_NPI_ONLY, facility_name: "Synthetic junk CCN comparable via NPI",
      effective_date: Date.new(2000, 1, 1)
    )
    Corvid::NpiCcnCrosswalk.create!(
      npi: CAH_NPI_ONLY, ccn: CAH_UNRELATED_CCN,
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-JUNK-CCN-COMPARABLE",
      vendor_id: DEFAULT_VENDOR_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-JUNK-CCN-COMPARABLE"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-JUNK-CCN-COMPARABLE")

    assert_equal "120.00", row[:allowed]
    assert_nil row[:allowed_unavailable_reason]
    assert_pricing_check(row, status: "hold", reason: "paid_above_allowed")
    assert_equal 0, report.summary[:not_priced]
    assert_equal({ "USD" => "120.00" }, report.summary[:total_allowed])
  end

  test "NPI claim whose only in-effect crosswalk CCN is not CCN-shaped is not priced" do
    Corvid::NpiCcnCrosswalk.create!(
      npi: NPI_VENDOR_CROSSWALK, ccn: CAH_MALFORMED_LISTING_CCN,
      effective_date: Date.new(2000, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-VENDOR-NPI-BAD-XW-CCN",
      vendor_id: NPI_VENDOR_CROSSWALK,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-VENDOR-NPI-BAD-XW-CCN"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-VENDOR-NPI-BAD-XW-CCN")

    assert_nil row[:allowed]
    assert_equal CAH_MISSING_VENDOR_NPI_CCN, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_MISSING_VENDOR_NPI_CCN
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "CAH registry rows with none in effect on service date is not priced" do
    Corvid::CahFacility.unscoped.delete_all
    Corvid::CahFacility.create!(
      ccn: "991888", facility_name: "Expired synthetic CAH only row",
      effective_date: Date.new(1999, 1, 1), end_date: Date.new(2000, 12, 31)
    )
    Corvid::CahFacility.create!(
      ccn: "991777", facility_name: "Future synthetic CAH only row",
      effective_date: Date.new(2002, 1, 1)
    )
    seed_obligation_with_payment(
      obligation_id: "OB-CAH-NO-IN-EFFECT",
      vendor_id: DEFAULT_VENDOR_CCN,
      paid_cents: 18_000,
      payment_id: "PMT-CAH-NO-IN-EFFECT"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-CAH-NO-IN-EFFECT")

    assert_nil row[:allowed]
    assert_equal CAH_MISSING_REGISTRY, row[:allowed_unavailable_reason]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: CAH_MISSING_REGISTRY
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "PFS entry with zero computed rate is not priced" do
    Corvid::FeeScheduleEntry.delete_all
    seed_pfs_99213_at_120(release: CMS_RELEASE, effective_date: SERVICE_DATE, conversion_factor: 0)

    seed_obligation_with_payment(obligation_id: "OB-PFS-ZERO", payment_id: "PMT-PFS-ZERO")

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-PFS-ZERO")

    assert_nil row[:allowed]
    assert_equal "no positive rate", row[:allowed_unavailable_reason]
    assert_nil row[:difference]
    assert_pricing_check(row, status: "could_not_determine", missing: "no positive rate")
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
  end

  test "FFY claim in calendar 2000 is priced when PFS exists for that calendar year only" do
    fy2001_in_cal2000 = Date.new(2000, 11, 17)
    Corvid::FeeScheduleEntry.delete_all
    seed_pfs_99213_at_120(release: CMS_RELEASE, effective_date: Date.new(2000, 1, 1))

    seed_obligation_with_payment(
      obligation_id: "OB-FY-CAL",
      service_date: fy2001_in_cal2000,
      paid_cents: 12_000,
      payment_id: "PMT-FY-CAL"
    )

    row = row_for(run_replay(tenant: TENANT, fiscal_year: FY2001), "OB-FY-CAL")
    assert_equal "120.00", row[:allowed]
    assert_nil row[:allowed_unavailable_reason]
    assert_equal "0.00", row[:difference]
    assert_pricing_check(row, status: "pass")
  end

  # -- Historical paid unavailable reasons ------------------------------------

  test "paid is nil with no payment records" do
    seed_obligation_with_payment(
      obligation_id: "OB-NOPMT",
      with_payment: false
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-NOPMT")
    assert_nil row[:paid]
    assert_equal "no payment records", row[:paid_unavailable_reason]
    assert_equal "120.00", row[:allowed]
    assert_nil row[:difference]
    assert_pricing_check(row, status: "could_not_determine", missing: "no payment records")
    assert_equal 1, report.summary[:paid_unknown]
  end

  test "paid is nil when any payment amount is missing" do
    ob = seed_obligation_with_payment(obligation_id: "OB-NOAMT", payment_id: "PMT-NOAMT")
    with_tenant(TENANT) do
      Corvid::PrcPayment.where(prc_obligation_id: ob.id).update_all(amount_cents: nil)
    end

    row = row_for(run_replay(tenant: TENANT, fiscal_year: FY2001), "OB-NOAMT")
    assert_nil row[:paid]
    assert_equal "payment amount missing", row[:paid_unavailable_reason]
    assert_pricing_check(row, status: "could_not_determine", missing: "payment amount missing")
  end

  test "paid is nil on payment currency mismatch" do
    ob = seed_obligation_with_payment(obligation_id: "OB-CUR", payment_id: "PMT-CUR")
    with_tenant(TENANT) do
      Corvid::PrcPayment.where(prc_obligation_id: ob.id).update_all(currency_iso: "EUR")
    end

    row = row_for(run_replay(tenant: TENANT, fiscal_year: FY2001), "OB-CUR")
    assert_nil row[:paid]
    assert_equal "payment currency mismatch", row[:paid_unavailable_reason]
  end

  test "paid is nil when payment sum disagrees with obligation paid_amount" do
    ob = seed_obligation_with_payment(
      obligation_id: "OB-DISAGREE",
      paid_cents: 18_000,
      obligation_paid_cents: 17_000,
      payment_id: "PMT-DIS"
    )

    row = row_for(run_replay(tenant: TENANT, fiscal_year: FY2001), "OB-DISAGREE")
    assert_nil row[:paid]
    assert_equal "payment records disagree with obligation paid amount", row[:paid_unavailable_reason]
  end

  test "paid is nil when historical paid sum is zero" do
    seed_obligation_with_payment(
      obligation_id: "OB-PAID-ZERO",
      paid_cents: 0,
      payment_id: "PMT-PAID-ZERO"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-PAID-ZERO")

    assert_nil row[:paid]
    assert_equal "paid amount not positive", row[:paid_unavailable_reason]
    assert_pricing_check(row, status: "could_not_determine", missing: "paid amount not positive")
    assert_equal 1, report.summary[:paid_unknown]
    refute report.summary[:total_paid].key?("USD")
  end

  test "paid is nil when net payment sum is negative" do
    ob = seed_obligation_with_payment(
      obligation_id: "OB-PAID-NEG",
      paid_cents: 5_000,
      obligation_paid_cents: -5_000,
      payment_id: "PMT-PAID-NEG-A"
    )
    with_tenant(TENANT) do
      Corvid::PrcPayment.create!(
        prc_obligation: ob,
        payment_id: "PMT-PAID-NEG-B",
        amount_cents: -10_000,
        currency_iso: "USD",
        paid_date: SERVICE_DATE
      )
    end

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-PAID-NEG")

    assert_nil row[:paid]
    assert_equal "paid amount not positive", row[:paid_unavailable_reason]
    assert_pricing_check(row, status: "could_not_determine", missing: "paid amount not positive")
    assert_equal 1, report.summary[:paid_unknown]
    refute report.summary[:total_paid].key?("USD")
  end

  # -- Allowed unavailable reasons --------------------------------------------

  %w[unmapped\ procedure unmapped\ facility no\ cited\ release currency\ not\ priced].each do |reason|
    test "allowed unavailable reason #{reason}" do
      obligation_id = seed_for_allowed_reason(reason)
      report = run_replay(tenant: TENANT, fiscal_year: FY2001)
      row = row_for(report, obligation_id)
      assert_nil row[:allowed], reason
      assert_equal reason, row[:allowed_unavailable_reason], reason
      assert_pricing_check(row, status: "could_not_determine", missing: reason)
    end
  end

  test "JPY obligation uses minor units with exponent zero and is not priced in USD terms" do
    seed_obligation_with_payment(
      obligation_id: "OB-JPY",
      currency: "JPY",
      paid_cents: 18_000,
      payment_id: "PMT-JPY"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-JPY")

    assert_equal "JPY", row[:currency]
    assert_equal "18000", row[:paid]
    assert_nil row[:paid_unavailable_reason]
    assert_nil row[:allowed]
    assert_equal "currency not priced", row[:allowed_unavailable_reason]
    assert_equal({ "JPY" => "18000" }, report.summary[:total_paid])
    assert_pricing_check(row, status: "could_not_determine", missing: "currency not priced")
  end

  test "paid is payment sum when obligation paid_amount_cents is nil but payments exist" do
    seed_obligation_with_payment(
      obligation_id: "OB-NIL-OBL-PAID",
      paid_cents: 12_000,
      payment_id: "PMT-NIL-OBL",
      omit_obligation_paid_amount: true
    )

    row = row_for(run_replay(tenant: TENANT, fiscal_year: FY2001), "OB-NIL-OBL-PAID")
    assert_equal "120.00", row[:paid]
    assert_nil row[:paid_unavailable_reason]
  end

  test "clear rate with non-real source is not adjudication-grade" do
    Corvid::FeeScheduleEntry.delete_all
    seed_pfs_99213_at_120(
      release: "stub_v1_example",
      effective_date: SERVICE_DATE
    )

    seed_obligation_with_payment(obligation_id: "OB-STUB-LABEL", payment_id: "PMT-STUB-L")

    row = row_for(run_replay(tenant: TENANT, fiscal_year: FY2001), "OB-STUB-LABEL")
    assert_nil row[:allowed]
    assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
  end

  %w[Stub_v1_example STUB_v1].each do |stub_release|
    test "release label #{stub_release} is treated as stub for replay allowed" do
      Corvid::FeeScheduleEntry.delete_all
      seed_pfs_99213_at_120(release: stub_release, effective_date: SERVICE_DATE)

      obligation_id = "OB-STUB-#{stub_release.tr('_', '-')}"
      seed_obligation_with_payment(obligation_id: obligation_id, payment_id: "PMT-#{obligation_id}")

      row = row_for(run_replay(tenant: TENANT, fiscal_year: FY2001), obligation_id)
      assert_nil row[:allowed]
      assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
      assert_pricing_check(
        row,
        status: "could_not_determine",
        missing: "pricing not adjudication-grade"
      )
    end
  end

  test "pricing check passes when paid equals allowed" do
    seed_obligation_with_payment(
      obligation_id: "OB-PASS",
      paid_cents: 12_000,
      payment_id: "PMT-PASS"
    )

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-PASS")
    assert_equal "120.00", row[:paid]
    assert_equal "120.00", row[:allowed]
    assert_equal "0.00", row[:difference]
    assert_pricing_check(row, status: "pass")
    assert_equal 0, report.summary[:claims_with_difference]
  end

  # -- Summary and row shape --------------------------------------------------

  test "rows are ordered by obligation_id and omit patient identifiers" do
    %w[OB-ZZZ OB-AAA OB-MMM].each do |id|
      seed_obligation_with_payment(obligation_id: id, payment_id: "PMT-#{id}")
    end

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    ids = report.rows.map { |r| r[:obligation_id] }
    assert_equal %w[OB-AAA OB-MMM OB-ZZZ], ids

    report.rows.each do |row|
      assert row[:replay]
      refute row_includes_forbidden_keys?(row)
    end
  end

  test "summary counts obligations without service date separately from replay rows" do
    seed_obligation_with_payment(obligation_id: "OB-DATED", payment_id: "PMT-DATED")
    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: "SEA",
        obligation_id: "OB-NOSD",
        patient_dfn: "SYNTHDFN",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: nil,
        billed_amount_cents: 100,
        paid_amount_cents: 100,
        fiscal_year: FY2001,
        imported_at: Time.current
      )
    end

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    assert_equal 1, report.summary[:claims_replayed]
    assert_equal 1, report.summary[:not_replayed_missing_service_date]
    refute report.rows.any? { |r| r[:obligation_id] == "OB-NOSD" }
  end

  test "replay is tenant isolated and restores TenantContext" do
    seed_obligation_with_payment(obligation_id: "OB-HOME", payment_id: "PMT-HOME")
    with_tenant(OTHER_TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: "SEA",
        obligation_id: "OB-OTHER",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: SERVICE_DATE,
        billed_amount_cents: 100,
        paid_amount_cents: 100,
        fiscal_year: FY2001,
        imported_at: Time.current
      )
      Corvid::PrcPayment.create!(
        prc_obligation: Corvid::PrcObligation.find_by!(obligation_id: "OB-OTHER"),
        payment_id: "PMT-OTHER",
        amount_cents: 100,
        paid_date: SERVICE_DATE
      )
    end

    ambient = TENANT
    Corvid::TenantContext.current_tenant_identifier = ambient

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    assert_equal 1, report.rows.size
    assert_equal "OB-HOME", report.rows.first[:obligation_id]
    assert_equal ambient, Corvid::TenantContext.current_tenant_identifier
  end

  # -- CSV / JSON -------------------------------------------------------------

  test "to_csv includes replay columns and pricing check encoding" do
    seed_single_replay_fixture!
    csv = run_replay(tenant: TENANT, fiscal_year: FY2001).to_csv
    table = CSV.parse(csv, headers: true)

    %w[
      replay obligation_id currency paid paid_unavailable_reason allowed
      allowed_unavailable_reason difference rate_source recovery_confidence
      rate_source_release check_pricing
    ].each { |col| assert_includes table.headers, col }

    table.each do |row|
      assert_equal "true", row["replay"]
    end

    hold_row = table.find { |r| r["obligation_id"] == "OB-0001" }
    assert_match(/\Ahold: paid_above_allowed\z/, hold_row["check_pricing"]) if hold_row
  end

  test "to_json export bundles replay metadata and string keys" do
    seed_single_replay_fixture!
    parsed = JSON.parse(run_replay(tenant: TENANT, fiscal_year: FY2001).to_json)

    assert_equal true, parsed["replay"]
    assert_equal TENANT, parsed["tenant"]
    refute_nil parsed["generated_at"]
    assert parsed["filters"].is_a?(Hash)
    assert parsed["summary"].is_a?(Hash)
    assert_equal true, parsed["summary"]["replay"]
    assert parsed["claims"].is_a?(Array)
    assert parsed["claims"].first.key?("obligation_id")
  end

  # -- Check interface --------------------------------------------------------

  test "CheckResult enforces hold and could_not_determine invariants" do
    pass = Corvid::Claims::CheckResult.pass
    assert pass.pass?
    assert_equal :pass, pass.status

    hold = Corvid::Claims::CheckResult.hold("paid_above_allowed")
    assert hold.hold?
    assert_equal "paid_above_allowed", hold.reason_code

    indet = Corvid::Claims::CheckResult.could_not_determine("no rate for year")
    assert indet.could_not_determine?
    assert_equal "no rate for year", indet.missing

    assert_raises(ArgumentError) { Corvid::Claims::CheckResult.hold(nil) }
    assert_raises(ArgumentError) { Corvid::Claims::CheckResult.could_not_determine(nil) }
    assert_raises(ArgumentError) { Corvid::Claims::CheckResult.hold("") }
    assert_raises(ArgumentError) { Corvid::Claims::CheckResult.could_not_determine("") }
  end

  test "Check registry defaults to Pricing and reset restores defaults" do
    assert_includes Corvid::Claims::Check.registered.map(&:name), "pricing"

    bogus = Class.new do
      def name = "bogus"
      def call(_ctx) = Corvid::Claims::CheckResult.pass
    end.new
    Corvid::Claims::Check.register(bogus)
    assert_includes Corvid::Claims::Check.registered.map(&:name), "bogus"

    Corvid::Claims::Check.reset!
    names = Corvid::Claims::Check.registered.map(&:name)
    assert_includes names, "pricing"
    refute_includes names, "bogus"
  end

  test "Check.register rejects blank or duplicate names without changing the registry" do
    blank = Class.new do
      def name = "   "
      def call(_ctx) = Corvid::Claims::CheckResult.pass
    end.new
    duplicate_string = Class.new do
      def name = "pricing"
      def call(_ctx) = Corvid::Claims::CheckResult.pass
    end.new
    duplicate_symbol = Class.new do
      def name = :pricing
      def call(_ctx) = Corvid::Claims::CheckResult.pass
    end.new

    before = Corvid::Claims::Check.registered.map(&:name)

    assert_raises(ArgumentError) { Corvid::Claims::Check.register(blank) }
    assert_equal before, Corvid::Claims::Check.registered.map(&:name)

    assert_raises(ArgumentError) { Corvid::Claims::Check.register(duplicate_string) }
    assert_equal before, Corvid::Claims::Check.registered.map(&:name)

    assert_raises(ArgumentError) { Corvid::Claims::Check.register(duplicate_symbol) }
    assert_equal before, Corvid::Claims::Check.registered.map(&:name)
  end

  test "symbol-named check encodes hold in CSV and string keys in row checks" do
    seed_single_replay_fixture!
    second = Class.new do
      def name = :second
      def call(_ctx) = Corvid::Claims::CheckResult.hold("replay_spec_hold")
    end.new
    Corvid::Claims::Check.register(second)

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-0001")

    check = row[:checks]["second"]
    refute_nil check, "expected checks keyed by string name"
    assert_equal "hold", check[:status]
    assert_equal "replay_spec_hold", check[:reason]

    table = CSV.parse(report.to_csv, headers: true)
    assert_includes table.headers, "check_second"
    hold_row = table.find { |r| r["obligation_id"] == "OB-0001" }
    assert_equal "hold: replay_spec_hold", hold_row["check_second"]
  ensure
    Corvid::Claims::Check.reset!
  end

  test "report to_csv columns are fixed at replay time" do
    seed_single_replay_fixture!
    report = run_replay(tenant: TENANT, fiscal_year: FY2001)

    late = Class.new do
      def name = "late_column"
      def call(_ctx) = Corvid::Claims::CheckResult.pass
    end.new
    Corvid::Claims::Check.register(late)

    headers = CSV.parse(report.to_csv, headers: true).headers
    assert_includes headers, "check_pricing"
    refute_includes headers, "check_late_column"
  ensure
    Corvid::Claims::Check.reset!
  end

  test "to_csv prefixes formula-like obligation_id but not monetary difference strings" do
    seed_obligation_with_payment(
      obligation_id: "=OB-CSV-FORMULA",
      paid_cents: 10_000,
      payment_id: "PMT-FORMULA"
    )

    table = CSV.parse(run_replay(tenant: TENANT, fiscal_year: FY2001).to_csv, headers: true)
    formula_row = table.find { |r| r["obligation_id"] == "'=OB-CSV-FORMULA" }
    refute_nil formula_row
    assert_equal "-20.00", formula_row["difference"]
  end

  test "check call receives obligation in context" do
    seed_obligation_with_payment(obligation_id: "OB-CTX", payment_id: "PMT-CTX")
    seen = []
    probe = Class.new do
      define_method(:initialize) { |buf| @buf = buf }
      def name = "obligation_probe"
      def call(ctx)
        @buf << ctx[:obligation]
        Corvid::Claims::CheckResult.pass
      end
    end.new(seen)
    Corvid::Claims::Check.register(probe)

    run_replay(tenant: TENANT, fiscal_year: FY2001)

    assert_equal 1, seen.size
    assert_instance_of Corvid::PrcObligation, seen.first
    assert_equal "OB-CTX", seen.first.obligation_id
  ensure
    Corvid::Claims::Check.reset!
  end

  test "a check that raises yields could_not_determine without leaking the exception" do
    seed_single_replay_fixture!
    explosive = Class.new do
      def name = "explodes"
      def call(_ctx)
        raise "sensitive internal detail"
      end
    end.new
    Corvid::Claims::Check.register(explosive)

    report = run_replay(tenant: TENANT, fiscal_year: FY2001)
    row = row_for(report, "OB-0001")
    check = row[:checks]["explodes"]
    assert_equal "could_not_determine", check[:status]
    refute_includes check[:missing].to_s, "sensitive internal detail"
  ensure
    Corvid::Claims::Check.reset!
  end

  test "a check returning a non-CheckResult yields could_not_determine" do
    seed_single_replay_fixture!
    bad = Class.new do
      def name = "not_a_result"
      def call(_ctx) = :nope
    end.new
    Corvid::Claims::Check.register(bad)

    row = row_for(run_replay(tenant: TENANT, fiscal_year: FY2001), "OB-0001")
    check = row[:checks]["not_a_result"]
    assert_equal "could_not_determine", check[:status]
    refute_includes check[:missing].to_s, "nope"
  ensure
    Corvid::Claims::Check.reset!
  end

  # -- Replay mutates nothing -------------------------------------------------

  test "replay changes no obligations payments analyses or billing tables" do
    seed_obligation_with_payment(obligation_id: "OB-IMMUTABLE", payment_id: "PMT-IMM")
    with_tenant(TENANT) do
      Corvid::Payment.create!(
        tenant_identifier: TENANT,
        facility_identifier: "SEA",
        patient_identifier: "pt_syn_replay_spec",
        payment_identifier: "pay-spec-001",
        amount_cents: 500,
        status: "succeeded"
      )
      Corvid::BillingTransaction.create!(
        tenant_identifier: TENANT,
        facility_identifier: "SEA",
        transaction_type: "payment",
        status: "completed"
      )
    end

    before = payment_surface_snapshot

    run_replay(tenant: TENANT, fiscal_year: FY2001)

    after = payment_surface_snapshot
    PAYMENT_TABLES.each do |table|
      assert_equal before[table][:count], after[table][:count], "#{table} row count changed"
      assert_equal before[table][:digest], after[table][:digest], "#{table} contents changed"
    end
  end

  private

  def run_replay(**kwargs)
    Corvid::Claims::Replay.run(**kwargs)
  end

  def row_for(report, obligation_id)
    row = report.rows.find { |r| r[:obligation_id] == obligation_id }
    refute_nil row, "expected row for #{obligation_id}"
    row
  end

  def assert_pricing_check(row, status:, reason: nil, missing: nil)
    check = row[:checks]["pricing"]
    refute_nil check, "expected pricing check"
    assert_equal status, check[:status]
    if status == "hold"
      assert_equal reason, check[:reason]
    elsif status == "could_not_determine"
      assert_equal missing, check[:missing]
    end
  end

  def assert_non_pfs_clear_real_not_adjudication_grade(row, report:)
    assert_equal "real", row[:rate_source]
    assert_equal "clear", row[:recovery_confidence]
    assert_nil row[:allowed]
    assert_equal "pricing not adjudication-grade", row[:allowed_unavailable_reason]
    assert_nil row[:difference]
    assert_pricing_check(
      row,
      status: "could_not_determine",
      missing: "pricing not adjudication-grade"
    )
    assert_equal 1, report.summary[:not_priced]
    assert_equal({}, report.summary[:total_allowed])
    refute report.summary[:total_allowed].key?("USD")
  end

  OUTPATIENT_REPLAY_SPEC = {
    hcpcs: "12345", apc: "5071",
    description: "Synthetic outpatient replay procedure"
  }.freeze

  def seed_real_ipps_hip(release:)
    Corvid::IppsDrgWeight.create!(
      fiscal_year: FY2001, drg_code: "470", relative_weight: 2.0743, release_label: release
    )
    Corvid::IppsHospitalRate.create!(
      fiscal_year: FY2001, locality: "NATIONAL",
      base_rate: 6_000.0, wage_index: 1.0, release_label: release
    )
  end

  def seed_real_opps(release:)
    Corvid::PrcProcedureDictionary.register("OUTPATIENT_REPLAY_SPEC", **OUTPATIENT_REPLAY_SPEC)
    Corvid::OppsApcWeight.create!(
      calendar_year: SERVICE_DATE.year, apc_code: "5071",
      relative_weight: 25.4378, release_label: release
    )
    Corvid::OppsConversionFactor.create!(
      calendar_year: SERVICE_DATE.year, locality: "NATIONAL",
      conversion_factor: 70.0, release_label: release
    )
  end

  def seed_real_asc(vendor_id:, release:)
    Corvid::PrcProcedureDictionary.register("OUTPATIENT_REPLAY_SPEC", **OUTPATIENT_REPLAY_SPEC)
    Corvid::AscHcpcsRate.create!(
      calendar_year: SERVICE_DATE.year, hcpcs_code: "12345",
      payment_indicator: "G2", payment_weight: 20.0, release_label: release
    )
    Corvid::AscConversionFactor.create!(
      calendar_year: SERVICE_DATE.year, locality: "NATIONAL",
      conversion_factor: 42.0, release_label: release
    )
    Corvid::AscFacility.create!(ccn: vendor_id, effective_date: Date.new(2000, 1, 1))
  end

  def row_includes_forbidden_keys?(row)
    keys = row.keys + row.fetch(:checks, {}).values.flat_map(&:keys)
    FORBIDDEN_ROW_KEYS.any? { |k| keys.include?(k) }
  end

  def seed_single_replay_fixture!
    seed_obligation_with_payment(
      obligation_id: "OB-0001",
      paid_cents: 18_000,
      payment_id: "PMT-OB-0001"
    )
  end

  def seed_unrelated_cah_registry!
    Corvid::CahFacility.create!(
      ccn: CAH_UNRELATED_CCN,
      facility_name: "Unrelated synthetic CAH",
      effective_date: Date.new(2000, 1, 1)
    )
  end

  def seed_pfs_99213_at_120(release:, effective_date:, conversion_factor: 120.0)
    Corvid::FeeScheduleEntry.create!(
      cpt_code: "99213",
      locality: LOCALITY,
      effective_date: effective_date,
      work_rvu: 1.0,
      pe_rvu: 0,
      mp_rvu: 0,
      work_gpci: 1.0,
      pe_gpci: 1.0,
      mp_gpci: 1.0,
      conversion_factor: conversion_factor,
      release_label: release
    )
  end

  def seed_obligation_with_payment(
    obligation_id:,
    procedure: "OFFICE_VISIT_EST",
    service_date: SERVICE_DATE,
    facility: "SEA",
    vendor_id: DEFAULT_VENDOR_CCN,
    paid_cents: 18_000,
    obligation_paid_cents: nil,
    omit_obligation_paid_amount: false,
    currency: "USD",
    with_payment: true,
    payment_id: nil
  )
    obligation_paid_cents = paid_cents if obligation_paid_cents.nil? && !omit_obligation_paid_amount
    with_tenant(TENANT) do
      ob = Corvid::PrcObligation.create!(
        facility_identifier: facility,
        obligation_id: obligation_id,
        patient_dfn: "SYNTHDFN",
        vendor_id: vendor_id,
        procedure_code: procedure,
        service_date: service_date,
        billed_amount_cents: paid_cents,
        paid_amount_cents: omit_obligation_paid_amount ? nil : obligation_paid_cents,
        currency_iso: currency,
        fiscal_year: FY2001,
        source_file: "fy01.prc",
        imported_at: Time.current
      )
      if with_payment
        Corvid::PrcPayment.create!(
          prc_obligation: ob,
          payment_id: payment_id || "PMT-#{obligation_id}",
          amount_cents: paid_cents,
          currency_iso: currency,
          paid_date: service_date
        )
      end
      ob
    end
  end

  def seed_for_allowed_reason(reason)
    case reason
    when "unmapped procedure"
      seed_obligation_with_payment(
        obligation_id: "OB-UNMAPPED-PROC",
        procedure: "UNKNOWN_PROC_CODE",
        payment_id: "PMT-UNMAPPED-P"
      )
      "OB-UNMAPPED-PROC"
    when "unmapped facility"
      seed_obligation_with_payment(
        obligation_id: "OB-UNMAPPED-FAC",
        facility: "XYZ",
        payment_id: "PMT-UNMAPPED-F"
      )
      "OB-UNMAPPED-FAC"
    when "no cited release"
      Corvid::FeeScheduleEntry.delete_all
      seed_pfs_99213_at_120(release: "", effective_date: SERVICE_DATE)
      seed_obligation_with_payment(obligation_id: "OB-NO-RELEASE", payment_id: "PMT-NOREL")
      "OB-NO-RELEASE"
    when "currency not priced"
      seed_obligation_with_payment(
        obligation_id: "OB-EUR",
        currency: "EUR",
        paid_cents: 10_000,
        payment_id: "PMT-EUR"
      )
      "OB-EUR"
    else
      flunk "unknown reason #{reason}"
    end
  end

  def payment_surface_snapshot
    PAYMENT_TABLES.index_with { |table| table_digest(table) }
  end

  def table_digest(table_name)
    conn = ActiveRecord::Base.connection
    columns = conn.columns(table_name).map(&:name).sort
    sql = "SELECT #{columns.map { |c| conn.quote_column_name(c) }.join(', ')} FROM #{table_name} ORDER BY id"
    payload = conn.select_rows(sql).map { |row| row.join("\t") }.join("\n")
    { count: conn.select_value("SELECT COUNT(*) FROM #{table_name}").to_i, digest: Digest::SHA256.hexdigest(payload) }
  end
end
