# frozen_string_literal: true

require "test_helper"

# Lookup for OPPS Addendum Q tribal drug add-ons (#341). Either prices from a
# loaded row or says "could not price" with a reason: never a standard OPPS
# rate, never zero, never nil-as-success. All data synthetic.
class Corvid::OppsTribalDrugAddonProviderTest < ActiveSupport::TestCase
  SHA = ("c3" * 32).freeze
  URL = "https://example.test/addendum_q_cy2026.csv"

  setup do
    add_row(2026, "J9999", "ihs", "111.11")
    add_row(2026, "Q9999", "tribal", "2222.22")
    add_row(2025, "J0001", "ihs", "33.33")
  end

  def add_row(year, hcpcs, facility_class, amount)
    Corvid::OppsTribalDrugAddon.create!(
      calendar_year: year, hcpcs_code: hcpcs, facility_class: facility_class,
      addon_payment: BigDecimal(amount), release_label: "synthetic_cy#{year}_q",
      source_url: URL, source_checksum_sha256: SHA
    )
  end

  def lookup(hcpcs_code: "J9999", date: Date.new(2026, 6, 15), facility_class: "ihs")
    Corvid::OppsTribalDrugAddonProvider.lookup(hcpcs_code: hcpcs_code, date: date, facility_class: facility_class)
  end

  def assert_could_not_price(result, reason)
    assert_equal :could_not_price, result.status
    refute result.priced?
    assert_nil result.addon_payment
    assert_equal reason, result.reason
  end

  test "SOURCE is opps_addendum_q" do
    assert_equal :opps_addendum_q, Corvid::OppsTribalDrugAddonProvider::SOURCE
  end

  test "prices from the matching row with provenance" do
    result = lookup
    assert_kind_of Corvid::OppsTribalDrugAddonProvider::Result, result
    assert_equal :priced, result.status
    assert result.priced?
    assert_nil result.reason
    assert_kind_of BigDecimal, result.addon_payment
    assert_equal BigDecimal("111.11"), result.addon_payment
    assert_equal "synthetic_cy2026_q", result.release_label
    assert_equal URL, result.source_url
    assert_equal SHA, result.source_checksum_sha256
    assert_equal 2026, result.calendar_year
  end

  test "prices a tribal row for a tribal lookup" do
    result = lookup(hcpcs_code: "Q9999", facility_class: "tribal")
    assert result.priced?
    assert_equal BigDecimal("2222.22"), result.addon_payment
  end

  test "normalizes hcpcs with strip and upcase and facility class with strip and downcase" do
    result = lookup(hcpcs_code: "  j9999 ", facility_class: " IHS ")
    assert result.priced?
    assert_equal BigDecimal("111.11"), result.addon_payment
  end

  test "uses date.year, so Dec 31 does not use next year's rows" do
    assert_could_not_price(lookup(date: Date.new(2025, 12, 31)), :no_addendum_q_row)
    assert lookup(date: Date.new(2026, 1, 1)).priced?
  end

  test "Dec 31 prices from its own year's row" do
    result = lookup(hcpcs_code: "J0001", date: Date.new(2025, 12, 31))
    assert result.priced?
    assert_equal 2025, result.calendar_year
    assert_equal BigDecimal("33.33"), result.addon_payment
  end

  test "could not price when no row exists for the hcpcs" do
    assert_could_not_price(lookup(hcpcs_code: "J8888"), :no_addendum_q_row)
  end

  test "could not price when the row exists only for another year" do
    assert_could_not_price(lookup(hcpcs_code: "J0001"), :no_addendum_q_row)
  end

  test "an ihs row does not price a tribal lookup" do
    assert_could_not_price(lookup(hcpcs_code: "J9999", facility_class: "tribal"), :no_addendum_q_row)
  end

  test "a tribal row does not price an ihs lookup" do
    assert_could_not_price(lookup(hcpcs_code: "Q9999", facility_class: "ihs"), :no_addendum_q_row)
  end

  test "nil or blank hcpcs is could not price with missing_hcpcs" do
    [ nil, "", "   " ].each do |hcpcs|
      assert_could_not_price(lookup(hcpcs_code: hcpcs), :missing_hcpcs)
    end
  end

  test "nil date is could not price with missing_date" do
    assert_could_not_price(lookup(date: nil), :missing_date)
  end

  test "non-Date date is could not price with invalid_date" do
    [ "2026-06-15", 2026, Time.utc(2026, 6, 15) ].each do |bad|
      assert_could_not_price(lookup(date: bad), :invalid_date)
    end
  end

  test "checks hcpcs before date and date before facility class" do
    assert_could_not_price(lookup(hcpcs_code: nil, date: "2026-06-15", facility_class: "cah"), :missing_hcpcs)
    assert_could_not_price(lookup(date: "2026-06-15", facility_class: "cah"), :invalid_date)
    assert_could_not_price(lookup(date: nil, facility_class: "cah"), :missing_date)
  end

  test "nil, blank or unknown facility class is could not price with unknown_facility_class" do
    [ nil, "", "  ", "standard", "cah" ].each do |fc|
      assert_could_not_price(lookup(facility_class: fc), :unknown_facility_class)
    end
  end

  test "does not fall back to standard OPPS pricing for an unknown hcpcs" do
    # Standard OPPS data is loaded for the year; it must not be consulted.
    Corvid::OppsApcWeight.create!(calendar_year: 2026, apc_code: "9999", relative_weight: 1.2345)
    Corvid::OppsConversionFactor.create!(calendar_year: 2026, locality: "NATIONAL", conversion_factor: 77.77)
    assert_could_not_price(lookup(hcpcs_code: "J8888"), :no_addendum_q_row)
    # "9999" matches an APC code but is not a 5-character HCPCS: refused before any lookup.
    assert_could_not_price(lookup(hcpcs_code: "9999"), :invalid_hcpcs)
  end

  test "empty table is could not price, never zero" do
    Corvid::OppsTribalDrugAddon.delete_all
    result = lookup
    assert_could_not_price(result, :year_not_loaded)
    refute_equal 0, result.addon_payment
  end

  # -- gate round 2 ----------------------------------------------------------

  test "year with no rows at all is could not price with year_not_loaded" do
    assert_could_not_price(lookup(date: Date.new(2027, 3, 1)), :year_not_loaded)
    assert_could_not_price(lookup(hcpcs_code: "J0001", date: Date.new(2024, 12, 31)), :year_not_loaded)
  end

  test "year with rows but no match for hcpcs and class stays no_addendum_q_row" do
    assert_could_not_price(lookup(hcpcs_code: "J8888", date: Date.new(2025, 6, 1)), :no_addendum_q_row)
    assert_could_not_price(lookup(hcpcs_code: "J0001", date: Date.new(2025, 6, 1), facility_class: "tribal"),
                           :no_addendum_q_row)
  end

  test "input checks still win over year_not_loaded" do
    empty_year = Date.new(2027, 3, 1)
    assert_could_not_price(lookup(hcpcs_code: nil, date: empty_year), :missing_hcpcs)
    assert_could_not_price(lookup(date: empty_year, facility_class: "cah"), :unknown_facility_class)
  end

  # -- gate round 3 ----------------------------------------------------------

  MALFORMED_HCPCS = [
    "\u017F9999",       # Latin small long s; Unicode upcase gives "S9999"
    "\u01319999",       # Latin small dotless i; Unicode upcase gives "I9999"
    " \u01319999 ",     # dotless i with surrounding ASCII whitespace
    "\uFF339999",       # fullwidth S
    "S999",             # 4 characters
    "S99999",           # 6 characters
    "S-999",
    "S 999"
  ].freeze

  test "malformed hcpcs is could not price with invalid_hcpcs and never prices" do
    add_row(2026, "S9999", "ihs", "444.44")
    add_row(2026, "I9999", "ihs", "555.55")
    MALFORMED_HCPCS.each do |hcpcs|
      result = lookup(hcpcs_code: hcpcs)
      assert_equal :could_not_price, result.status, "expected could_not_price for #{hcpcs.inspect}"
      assert_nil result.addon_payment, "expected nil addon_payment for #{hcpcs.inspect}"
      assert_equal :invalid_hcpcs, result.reason, "expected invalid_hcpcs for #{hcpcs.inspect}"
    end
  end

  test "ASCII lower-case hcpcs with surrounding ASCII whitespace still prices" do
    add_row(2026, "S9999", "ihs", "444.44")
    result = lookup(hcpcs_code: " \ts9999 \n")
    assert result.priced?
    assert_equal BigDecimal("444.44"), result.addon_payment
  end

  test "malformed hcpcs is checked before date and facility class" do
    add_row(2026, "S9999", "ihs", "444.44")
    assert_could_not_price(lookup(hcpcs_code: "\u017F9999", date: nil), :invalid_hcpcs)
    assert_could_not_price(lookup(hcpcs_code: "S999", date: "2026-06-15", facility_class: "cah"), :invalid_hcpcs)
    assert_could_not_price(lookup(hcpcs_code: "S-999", facility_class: nil), :invalid_hcpcs)
  end

  test "nil or blank hcpcs stays missing_hcpcs, not invalid_hcpcs" do
    [ nil, "", "   " ].each do |hcpcs|
      assert_could_not_price(lookup(hcpcs_code: hcpcs, date: nil), :missing_hcpcs)
    end
  end
end
