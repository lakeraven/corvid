# frozen_string_literal: true

require "test_helper"

# Parser for the canonical CSV of OPPS Addendum Q tribal drug add-ons (#341).
# All rates are synthetic.
class Corvid::CmsOppsAddendumQParserTest < ActiveSupport::TestCase
  HEADER = "calendar_year,hcpcs_code,facility_class,addon_payment"

  def parse(csv, year: 2026)
    Corvid::CmsOppsAddendumQParser.parse(csv, calendar_year: year)
  end

  def assert_malformed(csv, year: 2026)
    assert_raises(Corvid::CmsOppsAddendumQParser::MalformedFileError, "expected MalformedFileError for #{csv.inspect}") do
      parse(csv, year: year)
    end
  end

  # One data row under the canonical header.
  def one_row(row)
    "#{HEADER}\n#{row}\n"
  end

  def payment_of(raw)
    parse(one_row("2026,J9999,ihs,#{raw}"))[0][:addon_payment]
  end

  test "returns rows with calendar year, hcpcs, facility class and BigDecimal add-on" do
    rows = parse(<<~CSV)
      calendar_year,hcpcs_code,facility_class,addon_payment
      2026,J9999,ihs,111.11
      2026,Q9999,tribal,2222.22
    CSV
    assert_equal 2, rows.size
    assert_equal({ calendar_year: 2026, hcpcs_code: "J9999", facility_class: "ihs",
                   addon_payment: BigDecimal("111.11") }, rows[0])
    assert_kind_of BigDecimal, rows[1][:addon_payment]
    assert_equal BigDecimal("2222.22"), rows[1][:addon_payment]
  end

  test "accepts an IO as well as a string" do
    rows = parse(StringIO.new(one_row("2026,J0001,ihs,33.33")))
    assert_equal 1, rows.size
  end

  test "strips and upcases hcpcs, strips and downcases facility class" do
    rows = parse(one_row("2026,  j9999 , IHS ,111.11"))
    assert_equal "J9999", rows[0][:hcpcs_code]
    assert_equal "ihs", rows[0][:facility_class]
  end

  test "ignores UTF-8 BOM, comment lines and blank lines" do
    csv = "\xEF\xBB\xBF" + <<~CSV
      # synthetic addendum q

      # second leading comment
      calendar_year,hcpcs_code,facility_class,addon_payment

      2026,J9999,ihs,111.11

      2026,Q9999,tribal,2222.22
    CSV
    assert_equal 2, parse(csv).size
  end

  test "parses dollar sign and thousands separator" do
    assert_equal BigDecimal("1234.50"), payment_of(%("$1,234.50"))
  end

  test "raises when a required column is missing" do
    assert_malformed("hcpcs_code,addon_payment\nJ9999,111.11\n")
    assert_malformed("hcpcs_code,facility_class\nJ9999,ihs\n")
    assert_malformed("facility_class,addon_payment\nihs,111.11\n")
    assert_malformed("calendar_year,hcpcs_code,addon_payment\n2026,J9999,111.11\n")
    assert_malformed("calendar_year,hcpcs_code,facility_class\n2026,J9999,ihs\n")
    assert_malformed("calendar_year,facility_class,addon_payment\n2026,ihs,111.11\n")
  end

  test "raises when the calendar_year column is missing" do
    assert_malformed("hcpcs_code,facility_class,addon_payment\nJ9999,ihs,111.11\n")
  end

  test "raises when header row is absent" do
    assert_malformed("2026,J9999,ihs,111.11\n")
  end

  test "raises on non-numeric addon_payment" do
    assert_malformed(one_row("2026,J9999,ihs,abc"))
  end

  test "raises on letter-O-as-zero addon_payment" do
    assert_malformed(one_row("2026,J9999,ihs,12O.34"))
  end

  test "raises on empty addon_payment" do
    assert_malformed(one_row("2026,J9999,ihs,"))
  end

  test "raises on zero addon_payment" do
    assert_malformed(one_row("2026,J9999,ihs,0.00"))
  end

  test "raises on negative addon_payment" do
    assert_malformed(one_row("2026,J9999,ihs,-111.11"))
  end

  test "raises on facility class outside FACILITY_CLASSES" do
    assert_malformed(one_row("2026,J9999,standard,111.11"))
    assert_malformed(one_row("2026,J9999,,111.11"))
  end

  test "raises on blank hcpcs with a non-blank rest of row" do
    assert_malformed(one_row("2026, ,ihs,111.11"))
  end

  test "raises on duplicate hcpcs and facility class within the file" do
    assert_malformed(<<~CSV)
      calendar_year,hcpcs_code,facility_class,addon_payment
      2026,J9999,ihs,111.11
      2026,j9999 ,IHS,2222.22
    CSV
  end

  test "same hcpcs for both facility classes is not a duplicate" do
    rows = parse(<<~CSV)
      calendar_year,hcpcs_code,facility_class,addon_payment
      2026,J9999,ihs,111.11
      2026,J9999,tribal,2222.22
    CSV
    assert_equal 2, rows.size
  end

  test "raises on a file with header only" do
    assert_malformed("#{HEADER}\n")
  end

  test "raises on a file with only comments and blanks after the header" do
    assert_malformed("#{HEADER}\n# nothing\n\n")
  end

  test "raises on an empty file" do
    assert_malformed("")
  end

  # -- gate round 1 ----------------------------------------------------------

  test "raises when a row's calendar_year differs from the calendar_year argument" do
    assert_malformed(one_row("2025,J9999,ihs,111.11"), year: 2026)
    assert_malformed(<<~CSV, year: 2026)
      calendar_year,hcpcs_code,facility_class,addon_payment
      2026,J9999,ihs,111.11
      2027,Q9999,tribal,2222.22
    CSV
  end

  test "raises when a row's calendar_year is not an integer" do
    [ "", "abc", "2026.0", "26", "2O26" ].each do |raw|
      assert_malformed(one_row("#{raw},J9999,ihs,111.11"))
    end
  end

  test "row calendar_year matching the argument is accepted for another year" do
    rows = parse(one_row("2025,J9999,ihs,111.11"), year: 2025)
    assert_equal 2025, rows[0][:calendar_year]
  end

  test "raises on a row with more fields than the header (unquoted thousands separator)" do
    assert_malformed(one_row("2026,J9999,ihs,1,234.50"))
  end

  test "raises on a row with fewer fields than the header" do
    assert_malformed(one_row("2026,J9999,ihs"))
  end

  test "raises on a duplicate header name" do
    assert_malformed("calendar_year,hcpcs_code,facility_class,addon_payment,addon_payment\n2026,J9999,ihs,111.11,111.11\n")
  end

  test "raises on an unknown extra header" do
    assert_malformed("calendar_year,hcpcs_code,facility_class,addon_payment,note\n2026,J9999,ihs,111.11,x\n")
  end

  test "raises on addon_payment outside the decimal grammar" do
    [ %("12,50"), %("1,23"), %("111,11"), %("12,34.5"), "12.345", "0.004", "111.115",
      "1.", ".50", "$", "$$1.00", "1 234.00", "+1.00", "1e3", %("1,2345.00") ].each do |raw|
      assert_malformed(one_row("2026,J9999,ihs,#{raw}"))
    end
  end

  test "accepts addon_payment forms inside the decimal grammar" do
    assert_equal BigDecimal("1234.50"), payment_of(%("$1,234.50"))
    assert_equal BigDecimal("1234.5"), payment_of("1234.5")
    assert_equal BigDecimal("12345678.90"), payment_of(%("12,345,678.90"))
    assert_equal BigDecimal("7"), payment_of("7")
    assert_equal BigDecimal("111.11"), payment_of("$111.11")
  end

  test "strips header names before use" do
    rows = parse(" calendar_year, hcpcs_code , facility_class,addon_payment\n2026,J9999,ihs,111.11\n")
    assert_equal 1, rows.size
    assert_equal "J9999", rows[0][:hcpcs_code]
    assert_equal BigDecimal("111.11"), rows[0][:addon_payment]
  end

  test "raises on hcpcs that is not five alphanumeric characters" do
    [ "J99999", "J99", "J-999", "J 999", "J999_" ].each do |hcpcs|
      assert_malformed(one_row("2026,#{hcpcs},ihs,111.11"))
    end
  end

  test "accepts five-character alphanumeric hcpcs after upcase" do
    rows = parse(one_row("2026, q9999 ,tribal,111.11"))
    assert_equal "Q9999", rows[0][:hcpcs_code]
  end

  # -- gate round 2 ----------------------------------------------------------

  test "raises on a comment line after the header" do
    assert_malformed("#{HEADER}\n2026,J1234,ihs,1.00\n#2026,J9999,ihs,5.00\n")
    assert_malformed("#{HEADER}\n2026,J1234,ihs,1.00\n# note\n")
  end

  test "a commented-out data row after the header is never silently dropped" do
    csv = "#{HEADER}\n2026,J1234,ihs,1.00\n# 2026,J9999,ihs,5.00\n2026,J5555,ihs,2.00\n"
    assert_malformed(csv)
  end

  test "raises on a bare carriage return that is not part of CRLF" do
    assert_malformed("#{HEADER}\n2026,J1234,ihs,1.00\n# note\r2026,J5555,ihs,2.00\n")
    assert_malformed("#{HEADER}\r2026,J1234,ihs,1.00\n")
    assert_malformed("#{HEADER}\n2026,J1234,ihs,1.00\r")
  end

  test "accepts CRLF line endings throughout" do
    csv = "# synthetic\r\n#{HEADER}\r\n2026,J1234,ihs,1.00\r\n\r\n2026,J5555,tribal,2.00\r\n"
    rows = parse(csv)
    assert_equal 2, rows.size
    assert_equal [ "J1234", "J5555" ], rows.map { |r| r[:hcpcs_code] }
    assert_equal BigDecimal("2.00"), rows[1][:addon_payment]
  end

  test "skips truly empty lines anywhere" do
    rows = parse("\n\n#{HEADER}\n\n2026,J1234,ihs,1.00\n\n\n2026,J5555,ihs,2.00\n\n")
    assert_equal 2, rows.size
  end

  test "raises on a row consisting only of commas" do
    assert_malformed("#{HEADER}\n2026,J1234,ihs,1.00\n,,,\n")
    assert_malformed("#{HEADER}\n2026,J1234,ihs,1.00\n,,,,,,\n")
  end

  test "error message names the physical 1-based line number" do
    err = assert_raises(Corvid::CmsOppsAddendumQParser::MalformedFileError) do
      parse("# c\n#{HEADER}\n\n2026,J9999,ihs,abc\n")
    end
    assert_match(/\bline 4\b/, err.message)
  end

  test "error line number counts CRLF lines and leading comments" do
    err = assert_raises(Corvid::CmsOppsAddendumQParser::MalformedFileError) do
      parse("# a\r\n# b\r\n#{HEADER}\r\n2026,J1234,ihs,1.00\r\n\r\n2026,J9999,standard,2.00\r\n")
    end
    assert_match(/\bline 6\b/, err.message)
  end

  test "raises on leading zeros in the amount" do
    [ "00.50", %("0,123.00"), %("000,012"), "012", "$012.00", "00" ].each do |raw|
      assert_malformed(one_row("2026,J9999,ihs,#{raw}"))
    end
  end

  test "accepts a lone zero integer part" do
    assert_equal BigDecimal("0.50"), payment_of("0.50")
    assert_equal BigDecimal("0.5"), payment_of("$0.5")
  end

  test "amount must be below ten billion" do
    assert_equal BigDecimal("9999999999.99"), payment_of("9999999999.99")
    assert_equal BigDecimal("9999999999.99"), payment_of(%("9,999,999,999.99"))
    [ "10000000000", "10000000000.00", "99999999999.99", %("10,000,000,000") ].each do |raw|
      assert_malformed(one_row("2026,J9999,ihs,#{raw}"))
    end
  end

  test "raises on a control character in any field" do
    [ "2026,J1234\0,ihs,1.00", "2026,J1234,ihs,12.50\0", "2026,J1234,ihs\t,1.00",
      "2026,J1234,\vihs,1.00", "2026\0,J1234,ihs,1.00", "2026,\tJ1234,ihs,1.00" ].each do |row|
      assert_malformed(one_row(row))
    end
  end

  test "raises on a control character in a header field" do
    assert_malformed("calendar_year,hcpcs_code\t,facility_class,addon_payment\n2026,J1234,ihs,1.00\n")
  end

  test "checks hcpcs shape on the raw value before upcase" do
    assert_malformed(one_row("2026,\u00DFABCD,ihs,1.00"))
    assert_malformed(one_row("2026,\uFB01123,ihs,1.00"))
  end
end
