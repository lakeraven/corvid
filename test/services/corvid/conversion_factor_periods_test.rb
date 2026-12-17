# frozen_string_literal: true

require "minitest/mock"
require "test_helper"

# Mid-year conversion-factor periods (#352): rate providers and the
# outpatient analyzer path. Payment arithmetic (hard surface).
#
# A date of service must resolve to exactly one conversion factor. A gap
# or an overlap between effective periods is "could not price": the
# provider returns a Lookup with a nil rate and
# unpriced_reason :conversion_factor_period_unresolved, and the analyzer
# reports :no_rate_for_year without touching the stub provider or, for
# an ASC vendor, the OPPS path.
#
# All figures are synthetic. No IPPS wage rows are seeded, so the
# providers apply wage index 1.0.
class Corvid::ConversionFactorPeriodsTest < ActiveSupport::TestCase
  CY = 2026
  OPPS_WEIGHT = BigDecimal("12.3456")
  ASC_WEIGHT = BigDecimal("8.7654")
  UNRESOLVED = :conversion_factor_period_unresolved

  setup do
    Corvid::OppsApcWeight.create!(calendar_year: CY, apc_code: "5071", relative_weight: OPPS_WEIGHT)
    Corvid::AscHcpcsRate.create!(
      calendar_year: CY, hcpcs_code: "0102T", payment_indicator: "G2", payment_weight: ASC_WEIGHT
    )
  end

  PROVIDERS = {
    opps: { provider: "Corvid::OppsRateProvider", model: "Corvid::OppsConversionFactor",
            code_key: :apc_code, code: "5071", weight: OPPS_WEIGHT },
    asc: { provider: "Corvid::AscRateProvider", model: "Corvid::AscConversionFactor",
           code_key: :hcpcs_code, code: "0102T", weight: ASC_WEIGHT }
  }.freeze

  PROVIDERS.each do |name, cfg|
    define_method(:"#{name}_lookup") do |date, locality: "NATIONAL"|
      cfg[:provider].constantize.lookup_for(cfg[:code_key] => cfg[:code], locality: locality, date: date)
    end
    define_method(:"#{name}_rate") do |date, locality: "NATIONAL"|
      cfg[:provider].constantize.rate_for(cfg[:code_key] => cfg[:code], locality: locality, date: date)
    end

    # -- Whole-year rows: unchanged behaviour (regression) -----------------

    test "#{name}: whole-year row prices exactly as before" do
      model = cfg[:model].constantize
      model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: BigDecimal("50.0000"))
      # 12.3456 × 50 = 617.28 ; 8.7654 × 50 = 438.27
      expected = (cfg[:weight] * BigDecimal("50")).round(2)
      assert_equal expected, send(:"#{name}_rate", Date.new(CY, 3, 15))
    end

    test "#{name}: found lookup has unpriced_reason nil" do
      cfg[:model].constantize.create!(calendar_year: CY, locality: "NATIONAL",
                                      conversion_factor: BigDecimal("50.0000"))
      lookup = send(:"#{name}_lookup", Date.new(CY, 3, 15))
      refute_nil lookup
      refute_nil lookup.rate
      assert_nil lookup.unpriced_reason
    end

    # -- Two periods -------------------------------------------------------

    test "#{name}: Jun 30 prices with the first period's CF and Jul 1 with the second's" do
      seed_two_periods(cfg[:model].constantize)
      jun30 = send(:"#{name}_rate", Date.new(CY, 6, 30))
      jul1 = send(:"#{name}_rate", Date.new(CY, 7, 1))
      assert_equal (cfg[:weight] * BigDecimal("50")).round(2), jun30, "Jun 30 uses CF 50.0000"
      assert_equal (cfg[:weight] * BigDecimal("40")).round(2), jul1, "Jul 1 uses CF 40.0000"
    end

    test "#{name}: exact cents across the period boundary" do
      seed_two_periods(cfg[:model].constantize)
      expected = name == :opps ? [ "617.28", "493.82" ] : [ "438.27", "350.62" ]
      assert_equal BigDecimal(expected[0]), send(:"#{name}_rate", Date.new(CY, 6, 30))
      assert_equal BigDecimal(expected[1]), send(:"#{name}_rate", Date.new(CY, 7, 1))
    end

    # -- Not loaded --------------------------------------------------------

    test "#{name}: no CF rows for the year still returns nil (not loaded)" do
      cfg[:model].constantize.create!(calendar_year: CY - 1, locality: "NATIONAL",
                                      conversion_factor: BigDecimal("50.0000"))
      assert_nil send(:"#{name}_lookup", Date.new(CY, 3, 15))
      assert_nil send(:"#{name}_rate", Date.new(CY, 3, 15))
    end

    # -- Unresolved: gap / overlap ----------------------------------------

    test "#{name}: date in a CF gap returns an unpriced lookup, not nil and not a guess" do
      model = cfg[:model].constantize
      model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: BigDecimal("50.0000"),
                    effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 6, 30))
      model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: BigDecimal("40.0000"),
                    effective_date: Date.new(CY, 8, 1), end_date: Date.new(CY, 12, 31))
      lookup = send(:"#{name}_lookup", Date.new(CY, 7, 15))
      refute_nil lookup, "a gap is 'could not price', distinct from 'not loaded'"
      assert_nil lookup.rate
      assert_equal UNRESOLVED, lookup.unpriced_reason
      assert_nil send(:"#{name}_rate", Date.new(CY, 7, 15))
    end

    test "#{name}: date covered by two overlapping periods returns an unpriced lookup" do
      model = cfg[:model].constantize
      model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: BigDecimal("50.0000"),
                    effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 7, 31))
      model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: BigDecimal("40.0000"),
                    effective_date: Date.new(CY, 7, 1), end_date: Date.new(CY, 12, 31))
      lookup = send(:"#{name}_lookup", Date.new(CY, 7, 15))
      refute_nil lookup
      assert_nil lookup.rate
      assert_equal UNRESOLVED, lookup.unpriced_reason
      assert_nil send(:"#{name}_rate", Date.new(CY, 7, 15))
    end

    test "#{name}: date after the only period ends is unresolved, not priced with the year's value" do
      cfg[:model].constantize.create!(
        calendar_year: CY, locality: "NATIONAL", conversion_factor: BigDecimal("50.0000"),
        effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 6, 30)
      )
      lookup = send(:"#{name}_lookup", Date.new(CY, 7, 1))
      refute_nil lookup
      assert_nil lookup.rate
      assert_equal UNRESOLVED, lookup.unpriced_reason
    end

    test "#{name}: a locality gap does not borrow the NATIONAL row" do
      model = cfg[:model].constantize
      model.create!(calendar_year: CY, locality: "NATIONAL", conversion_factor: BigDecimal("50.0000"))
      model.create!(calendar_year: CY, locality: "01", conversion_factor: BigDecimal("45.0000"),
                    effective_date: Date.new(CY, 1, 1), end_date: Date.new(CY, 6, 30))
      lookup = send(:"#{name}_lookup", Date.new(CY, 9, 1), locality: "01")
      refute_nil lookup
      assert_nil lookup.rate
      assert_equal UNRESOLVED, lookup.unpriced_reason
    end
  end

  # -- Analyzer --------------------------------------------------------------

  ANALYZER_YEAR = 2009

  teardown do
    Corvid::PrcProcedureDictionary.reset!
    Corvid::PrcFacilityDictionary.reset!
  end

  test "analyzer: outpatient claim in an OPPS CF gap is unpriced and never reaches the stub" do
    register_outpatient_procedure
    seed_analyzer_opps_weight
    seed_gap(Corvid::OppsConversionFactor, ANALYZER_YEAR)

    service_date = Date.new(ANALYZER_YEAR, 7, 15)
    result = with_stub_forbidden do
      analyze_single_obligation(procedure: "OUTPATIENT_CF_TEST", paid: 5_000,
                                service_date: service_date, vendor_id: "REGULAR-HOSPITAL").results.first
    end
    assert_cf_unresolved(result, payment_system: :opps, service_date: service_date)
  end

  test "analyzer: outpatient claim in an OPPS CF overlap is unpriced and never reaches the stub" do
    register_outpatient_procedure
    seed_analyzer_opps_weight
    seed_overlap(Corvid::OppsConversionFactor, ANALYZER_YEAR)

    service_date = Date.new(ANALYZER_YEAR, 7, 15)
    result = with_stub_forbidden do
      analyze_single_obligation(procedure: "OUTPATIENT_CF_TEST", paid: 5_000,
                                service_date: service_date, vendor_id: "REGULAR-HOSPITAL").results.first
    end
    assert_cf_unresolved(result, payment_system: :opps, service_date: service_date)
  end

  test "analyzer: OPPS claim prices with the period covering its date" do
    register_outpatient_procedure
    seed_analyzer_opps_weight
    seed_two_periods(Corvid::OppsConversionFactor, year: ANALYZER_YEAR)

    result = analyze_single_obligation(procedure: "OUTPATIENT_CF_TEST", paid: 5_000,
                                       service_date: Date.new(ANALYZER_YEAR, 7, 1),
                                       vendor_id: "REGULAR-HOSPITAL").results.first
    assert_equal :opps, result.payment_system
    assert_equal :real, result.rate_source
    # 12.3456 × 40 × 1.0 = 493.824 → 493.82
    assert_in_delta 493.82, result.medicare_equivalent.to_f, 0.001
  end

  test "analyzer: ASC vendor with an unresolved ASC CF is unpriced, no OPPS fall-through, no stub" do
    register_outpatient_procedure
    Corvid::AscFacility.create!(ccn: "ASC-VENDOR-1", effective_date: Date.new(ANALYZER_YEAR, 1, 1))
    Corvid::AscHcpcsRate.create!(
      calendar_year: ANALYZER_YEAR, hcpcs_code: "12345", payment_indicator: "G2",
      payment_weight: ASC_WEIGHT
    )
    seed_gap(Corvid::AscConversionFactor, ANALYZER_YEAR)
    # OPPS data that WOULD price this date if the analyzer fell through.
    seed_analyzer_opps_weight
    Corvid::OppsConversionFactor.create!(calendar_year: ANALYZER_YEAR, locality: "NATIONAL",
                                         conversion_factor: BigDecimal("50.0000"))

    service_date = Date.new(ANALYZER_YEAR, 7, 15)
    result = with_stub_forbidden do
      analyze_single_obligation(procedure: "OUTPATIENT_CF_TEST", paid: 1_000,
                                service_date: service_date, vendor_id: "ASC-VENDOR-1").results.first
    end
    assert_cf_unresolved(result, payment_system: :asc, service_date: service_date)
  end

  # -- Round 2 (#352): provider precedence and date coercion ----------------
  # Synthetic year 2031, APC 9001, HCPCS 99901. An unresolved CF period
  # is reported even when the APC weight / ASC HCPCS rate row is missing:
  # the CF answer "could not determine" must not be masked as "not
  # loaded", which would let the analyzer reach the stub or OPPS.

  R2_YEAR = 2031

  PROVIDERS.each do |name, cfg|
    weightless = lambda do |date|
      code_key = cfg[:code_key]
      code = name == :opps ? "9001" : "99901"
      cfg[:provider].constantize.lookup_for(code_key => code, locality: "NATIONAL", date: date)
    end

    test "#{name}: unresolved CF is reported even when the #{name == :opps ? 'APC weight' : 'ASC HCPCS rate'} row is missing" do
      seed_gap(cfg[:model].constantize, R2_YEAR)
      lookup = weightless.call(Date.new(R2_YEAR, 7, 15))
      refute_nil lookup, "an unresolved CF must not be masked as 'not loaded' by a missing weight row"
      assert_nil lookup.rate
      assert_equal UNRESOLVED, lookup.unpriced_reason
    end

    test "#{name}: found CF with a missing weight row still returns nil" do
      cfg[:model].constantize.create!(calendar_year: R2_YEAR, locality: "NATIONAL",
                                      conversion_factor: BigDecimal("50.0000"))
      assert_nil weightless.call(Date.new(R2_YEAR, 7, 15))
    end

    test "#{name}: CF not loaded with a missing weight row still returns nil" do
      assert_nil weightless.call(Date.new(R2_YEAR, 7, 15))
    end

    test "#{name}: a Time service date prices with a whole-year row on Dec 31" do
      seed_r2_weight(name)
      cfg[:model].constantize.create!(calendar_year: R2_YEAR, locality: "NATIONAL",
                                      conversion_factor: BigDecimal("50.0000"))
      lookup = r2_lookup(name, cfg, Time.utc(R2_YEAR, 12, 31, 10))
      refute_nil lookup
      assert_nil lookup.unpriced_reason, "a Time on Dec 31 is Dec 31, inside the whole-year row"
      assert_equal (cfg[:weight] * BigDecimal("50")).round(2), lookup.rate
    end

    test "#{name}: a TimeWithZone service date prices with a whole-year row on Dec 31" do
      seed_r2_weight(name)
      cfg[:model].constantize.create!(calendar_year: R2_YEAR, locality: "NATIONAL",
                                      conversion_factor: BigDecimal("50.0000"))
      date = Time.utc(R2_YEAR, 12, 31, 10).in_time_zone("UTC")
      lookup = r2_lookup(name, cfg, date)
      refute_nil lookup
      assert_nil lookup.unpriced_reason
      assert_equal (cfg[:weight] * BigDecimal("50")).round(2), lookup.rate
    end

    test "#{name}: a Time on Jun 30 afternoon prices with the first period" do
      seed_r2_weight(name)
      seed_two_periods(cfg[:model].constantize, year: R2_YEAR)
      lookup = r2_lookup(name, cfg, Time.utc(R2_YEAR, 6, 30, 14))
      refute_nil lookup
      assert_nil lookup.unpriced_reason, "Jun 30 14:00 is Jun 30, covered by the Jan 1-Jun 30 period"
      assert_equal (cfg[:weight] * BigDecimal("50")).round(2), lookup.rate
    end

    test "#{name}: resolve(on:) treats a Time as its calendar date" do
      model = cfg[:model].constantize
      model.create!(calendar_year: R2_YEAR, locality: "NATIONAL", conversion_factor: BigDecimal("50.0000"))
      res = model.resolve(calendar_year: R2_YEAR, locality: "NATIONAL", on: Time.utc(R2_YEAR, 12, 31, 10))
      assert_equal :found, res.status
      assert_equal BigDecimal("50.0000"), res.row.conversion_factor
    end

    test "#{name}: resolve(on:) with a Time on Jun 30 afternoon picks the first period" do
      model = cfg[:model].constantize
      seed_two_periods(model, year: R2_YEAR)
      res = model.resolve(calendar_year: R2_YEAR, locality: "NATIONAL", on: Time.utc(R2_YEAR, 6, 30, 14))
      assert_equal :found, res.status
      assert_equal BigDecimal("50.0000"), res.row.conversion_factor
      assert_equal Date.new(R2_YEAR, 6, 30), res.row.end_date
    end
  end

  test "analyzer: OPPS claim with no APC weight and an unresolved OPPS CF is unpriced, no stub" do
    register_r2_procedure
    seed_gap(Corvid::OppsConversionFactor, R2_YEAR)

    service_date = Date.new(R2_YEAR, 7, 15)
    result = with_stub_forbidden do
      analyze_single_obligation(procedure: "OUTPATIENT_CF_R2", paid: 5_000,
                                service_date: service_date, vendor_id: "REGULAR-HOSPITAL").results.first
    end
    assert_cf_unresolved(result, payment_system: :opps, service_date: service_date)
  end

  test "analyzer: ASC vendor with no ASC HCPCS rate and an unresolved ASC CF does not fall through to OPPS" do
    register_r2_procedure
    Corvid::AscFacility.create!(ccn: "ASC-VENDOR-R2", effective_date: Date.new(R2_YEAR, 1, 1))
    seed_gap(Corvid::AscConversionFactor, R2_YEAR)
    # OPPS data that WOULD price this date if the analyzer fell through.
    Corvid::OppsApcWeight.create!(calendar_year: R2_YEAR, apc_code: "9001", relative_weight: OPPS_WEIGHT)
    Corvid::OppsConversionFactor.create!(calendar_year: R2_YEAR, locality: "NATIONAL",
                                         conversion_factor: BigDecimal("50.0000"))

    service_date = Date.new(R2_YEAR, 7, 15)
    result = with_stub_forbidden do
      analyze_single_obligation(procedure: "OUTPATIENT_CF_R2", paid: 1_000,
                                service_date: service_date, vendor_id: "ASC-VENDOR-R2").results.first
    end
    assert_cf_unresolved(result, payment_system: :asc, service_date: service_date)
  end

  # -- Round 3 (#352): a missing procedure code does not mask an unresolved CF
  # Synthetic year 2031, APC 9001, HCPCS 99901. A lookup with no code is
  # still answered "could not determine" when the CF period for the date
  # is unresolved; it stays nil (not loaded / no code) otherwise.

  R3_YEAR = 2031

  test "asc: lookup_for with a nil HCPCS reports an unresolved ASC CF period" do
    seed_gap(Corvid::AscConversionFactor, R3_YEAR)
    lookup = Corvid::AscRateProvider.lookup_for(hcpcs_code: nil, locality: "NATIONAL",
                                                date: Date.new(R3_YEAR, 7, 15))
    refute_nil lookup, "a missing HCPCS must not mask an unresolved ASC CF as 'not loaded'"
    assert_nil lookup.rate
    assert_equal UNRESOLVED, lookup.unpriced_reason
  end

  test "asc (control): lookup_for with a nil HCPCS returns nil when the ASC CF is found" do
    Corvid::AscConversionFactor.create!(calendar_year: R3_YEAR, locality: "NATIONAL",
                                        conversion_factor: BigDecimal("40.0000"))
    assert_nil Corvid::AscRateProvider.lookup_for(hcpcs_code: nil, locality: "NATIONAL",
                                                  date: Date.new(R3_YEAR, 7, 15))
  end

  test "asc (control): lookup_for with a nil HCPCS returns nil when no ASC CF is loaded" do
    assert_nil Corvid::AscRateProvider.lookup_for(hcpcs_code: nil, locality: "NATIONAL",
                                                  date: Date.new(R3_YEAR, 7, 15))
  end

  test "opps: lookup_for with a nil APC reports an unresolved OPPS CF period" do
    seed_gap(Corvid::OppsConversionFactor, R3_YEAR)
    lookup = Corvid::OppsRateProvider.lookup_for(apc_code: nil, locality: "NATIONAL",
                                                 date: Date.new(R3_YEAR, 7, 15))
    refute_nil lookup, "a missing APC must not mask an unresolved OPPS CF as 'not loaded'"
    assert_nil lookup.rate
    assert_equal UNRESOLVED, lookup.unpriced_reason
  end

  test "opps (control): lookup_for with a nil APC returns nil when the OPPS CF is found" do
    Corvid::OppsConversionFactor.create!(calendar_year: R3_YEAR, locality: "NATIONAL",
                                         conversion_factor: BigDecimal("50.0000"))
    assert_nil Corvid::OppsRateProvider.lookup_for(apc_code: nil, locality: "NATIONAL",
                                                   date: Date.new(R3_YEAR, 7, 15))
  end

  test "opps (control): lookup_for with a nil APC returns nil when no OPPS CF is loaded" do
    assert_nil Corvid::OppsRateProvider.lookup_for(apc_code: nil, locality: "NATIONAL",
                                                   date: Date.new(R3_YEAR, 7, 15))
  end

  test "analyzer: ASC vendor, procedure with an APC but no HCPCS, unresolved ASC CF is unpriced, no OPPS, no stub" do
    Corvid::PrcProcedureDictionary.register(
      "OUTPATIENT_CF_R3", hcpcs: nil, apc: "9001",
      description: "Synthetic outpatient procedure without HCPCS (round 3)"
    )
    Corvid::AscFacility.create!(ccn: "ASC-VENDOR-R3", effective_date: Date.new(R3_YEAR, 1, 1))
    seed_gap(Corvid::AscConversionFactor, R3_YEAR)
    # OPPS data that WOULD price this date if the analyzer fell through.
    Corvid::OppsApcWeight.create!(calendar_year: R3_YEAR, apc_code: "9001", relative_weight: OPPS_WEIGHT)
    Corvid::OppsConversionFactor.create!(calendar_year: R3_YEAR, locality: "NATIONAL",
                                         conversion_factor: BigDecimal("50.0000"))

    service_date = Date.new(R3_YEAR, 7, 15)
    result = with_stub_forbidden do
      analyze_single_obligation(procedure: "OUTPATIENT_CF_R3", paid: 1_000,
                                service_date: service_date, vendor_id: "ASC-VENDOR-R3").results.first
    end
    assert_cf_unresolved(result, payment_system: :asc, service_date: service_date)
  end

  private

  def seed_r2_weight(name)
    if name == :opps
      Corvid::OppsApcWeight.create!(calendar_year: R2_YEAR, apc_code: "9001", relative_weight: OPPS_WEIGHT)
    else
      Corvid::AscHcpcsRate.create!(calendar_year: R2_YEAR, hcpcs_code: "99901", payment_indicator: "G2",
                                   payment_weight: ASC_WEIGHT)
    end
  end

  def r2_lookup(name, cfg, date)
    code = name == :opps ? "9001" : "99901"
    cfg[:provider].constantize.lookup_for(cfg[:code_key] => code, locality: "NATIONAL", date: date)
  end

  def register_r2_procedure
    Corvid::PrcProcedureDictionary.register(
      "OUTPATIENT_CF_R2", hcpcs: "99901", apc: "9001",
      description: "Synthetic outpatient procedure (round 2)"
    )
  end

  def seed_two_periods(model, year: CY)
    model.create!(calendar_year: year, locality: "NATIONAL", conversion_factor: BigDecimal("50.0000"),
                  effective_date: Date.new(year, 1, 1), end_date: Date.new(year, 6, 30))
    model.create!(calendar_year: year, locality: "NATIONAL", conversion_factor: BigDecimal("40.0000"),
                  effective_date: Date.new(year, 7, 1), end_date: Date.new(year, 12, 31))
  end

  def seed_gap(model, year)
    model.create!(calendar_year: year, locality: "NATIONAL", conversion_factor: BigDecimal("50.0000"),
                  effective_date: Date.new(year, 1, 1), end_date: Date.new(year, 6, 30))
    model.create!(calendar_year: year, locality: "NATIONAL", conversion_factor: BigDecimal("40.0000"),
                  effective_date: Date.new(year, 8, 1), end_date: Date.new(year, 12, 31))
  end

  def seed_overlap(model, year)
    model.create!(calendar_year: year, locality: "NATIONAL", conversion_factor: BigDecimal("50.0000"),
                  effective_date: Date.new(year, 1, 1), end_date: Date.new(year, 7, 31))
    model.create!(calendar_year: year, locality: "NATIONAL", conversion_factor: BigDecimal("40.0000"),
                  effective_date: Date.new(year, 7, 1), end_date: Date.new(year, 12, 31))
  end

  def register_outpatient_procedure
    Corvid::PrcProcedureDictionary.register(
      "OUTPATIENT_CF_TEST", hcpcs: "12345", apc: "5071",
      description: "Synthetic outpatient procedure"
    )
  end

  def seed_analyzer_opps_weight
    Corvid::OppsApcWeight.create!(calendar_year: ANALYZER_YEAR, apc_code: "5071",
                                  relative_weight: OPPS_WEIGHT)
  end

  def with_stub_forbidden(&block)
    forbid = ->(**) { raise "OppsStubRateProvider must not be used when the CF period is unresolved" }
    Corvid::OppsStubRateProvider.stub(:rate_for, forbid, &block)
  end

  def assert_cf_unresolved(result, payment_system:, service_date:)
    assert_equal payment_system, result.payment_system
    assert_nil result.medicare_equivalent, "no rate may be guessed for an unresolved CF period"
    assert_nil result.overpayment
    assert_nil result.rate_source
    assert_equal :no_rate_for_year, result.recovery_confidence
    assert_match(/conversion factor/i, result.notes)
    assert_match(/could not be determined/i, result.notes)
    assert_includes result.notes, service_date.iso8601,
                    "notes must name the date the CF could not be determined for"
  end

  def analyze_single_obligation(procedure:, paid:, service_date:, vendor_id:)
    paid_str = format("%.2f", paid)
    sample = <<~PRC
      H^PRC_EXPORT^SEA^#{service_date.strftime("%Y%m%d")}^1
      O^OBL-TEST-1^DFN001^#{vendor_id}^#{procedure}^#{service_date.strftime("%Y%m%d")}^A^#{paid_str}^#{paid_str}^0.00^0.00^#{service_date.year}
      T^1^1^0^#{paid_str}^0.00
    PRC
    report = Corvid::PrcReportParser.parse(sample)
    Corvid::PrcOverpaymentAnalyzer.analyze(report)
  end
end
