# frozen_string_literal: true

require "test_helper"

# Parser for the canonical CSV of OPPS Addendum Q tribal drug add-ons (#341).
# All rates are synthetic.
class Corvid::CmsOppsAddendumQParserTest < ActiveSupport::TestCase

  def parse(csv, year: 2026)
    Corvid::CmsOppsAddendumQParser.parse(csv, calendar_year: year)
  end

  def assert_malformed(csv)
    assert_raises(Corvid::CmsOppsAddendumQParser::MalformedFileError) { parse(csv) }
  end

  test "returns rows with calendar year, hcpcs, facility class and BigDecimal add-on" do
    rows = parse(<<~CSV)
      hcpcs_code,facility_class,addon_payment
      J9999,ihs,111.11
      Q9999,tribal,2222.22
    CSV
    assert_equal 2, rows.size
    assert_equal({ calendar_year: 2026, hcpcs_code: "J9999", facility_class: "ihs",
                   addon_payment: BigDecimal("111.11") }, rows[0])
    assert_kind_of BigDecimal, rows[1][:addon_payment]
    assert_equal BigDecimal("2222.22"), rows[1][:addon_payment]
  end

  test "accepts an IO as well as a string" do
    rows = parse(StringIO.new("hcpcs_code,facility_class,addon_payment\nJ0001,ihs,33.33\n"))
    assert_equal 1, rows.size
  end

  test "strips and upcases hcpcs, strips and downcases facility class" do
    rows = parse("hcpcs_code,facility_class,addon_payment\n  j9999 , IHS ,111.11\n")
    assert_equal "J9999", rows[0][:hcpcs_code]
    assert_equal "ihs", rows[0][:facility_class]
  end

  test "ignores UTF-8 BOM, comment lines and blank lines" do
    csv = "\xEF\xBB\xBF" + <<~CSV
      # synthetic addendum q
      hcpcs_code,facility_class,addon_payment

      J9999,ihs,111.11
      # trailing comment

      Q9999,tribal,2222.22
    CSV
    assert_equal 2, parse(csv).size
  end

  test "parses dollar sign and thousands separator" do
    rows = parse(%(hcpcs_code,facility_class,addon_payment\nJ9999,ihs,"$1,234.50"\n))
    assert_equal BigDecimal("1234.50"), rows[0][:addon_payment]
  end

  test "raises when a required column is missing" do
    assert_malformed("hcpcs_code,addon_payment\nJ9999,111.11\n")
    assert_malformed("hcpcs_code,facility_class\nJ9999,ihs\n")
    assert_malformed("facility_class,addon_payment\nihs,111.11\n")
  end

  test "raises when header row is absent" do
    assert_malformed("J9999,ihs,111.11\n")
  end

  test "raises on non-numeric addon_payment" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\nJ9999,ihs,abc\n")
  end

  test "raises on letter-O-as-zero addon_payment" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\nJ9999,ihs,12O.34\n")
  end

  test "raises on empty addon_payment" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\nJ9999,ihs,\n")
  end

  test "raises on zero addon_payment" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\nJ9999,ihs,0.00\n")
  end

  test "raises on negative addon_payment" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\nJ9999,ihs,-111.11\n")
  end

  test "raises on facility class outside FACILITY_CLASSES" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\nJ9999,standard,111.11\n")
    assert_malformed("hcpcs_code,facility_class,addon_payment\nJ9999,,111.11\n")
  end

  test "raises on blank hcpcs with a non-blank rest of row" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\n ,ihs,111.11\n")
  end

  test "raises on duplicate hcpcs and facility class within the file" do
    assert_malformed(<<~CSV)
      hcpcs_code,facility_class,addon_payment
      J9999,ihs,111.11
      j9999 ,IHS,2222.22
    CSV
  end

  test "same hcpcs for both facility classes is not a duplicate" do
    rows = parse(<<~CSV)
      hcpcs_code,facility_class,addon_payment
      J9999,ihs,111.11
      J9999,tribal,2222.22
    CSV
    assert_equal 2, rows.size
  end

  test "raises on a file with header only" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\n")
  end

  test "raises on a file with only comments and blanks after the header" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\n# nothing\n\n")
  end

  test "raises on an empty file" do
    assert_malformed("")
  end
end
