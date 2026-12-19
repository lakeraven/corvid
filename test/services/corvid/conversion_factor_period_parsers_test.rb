# frozen_string_literal: true

require "test_helper"

# Mid-year conversion-factor periods (#352): optional effective_date /
# end_date columns (ISO YYYY-MM-DD) in the OPPS and ASC conversion
# factor files. Every parsed row carries both keys (nil when the column
# is absent or blank). A malformed date, a date outside calendar_year,
# or end_date before effective_date raises MalformedFileError. Rates
# are synthetic.
class Corvid::ConversionFactorPeriodParsersTest < ActiveSupport::TestCase
  CY = 2026

  PARSERS = {
    opps: "Corvid::CmsOppsParser",
    asc: "Corvid::CmsAscParser"
  }.freeze

  PARSERS.each do |name, parser_name|
    define_method(:"#{name}_parse") do |csv|
      parser_name.constantize.parse_conversion_factors(csv, calendar_year: CY)
    end

    test "#{name}: file without date columns parses as before, with nil date keys" do
      rows = send(:"#{name}_parse", <<~CSV)
        locality,conversion_factor,wage_index
        NATIONAL,50.0000,1.0000
        01,45.0000,1.0500
      CSV
      assert_equal 2, rows.size
      national = rows.find { |r| r[:locality] == "NATIONAL" }
      assert_equal BigDecimal("50.0000"), national[:conversion_factor]
      assert_equal BigDecimal("1.0000"), national[:wage_index]
      assert_equal CY, national[:calendar_year]
      rows.each do |row|
        assert row.key?(:effective_date), "every row carries :effective_date"
        assert row.key?(:end_date), "every row carries :end_date"
        assert_nil row[:effective_date]
        assert_nil row[:end_date]
      end
    end

    test "#{name}: parses ISO effective_date and end_date into Dates" do
      rows = send(:"#{name}_parse", <<~CSV)
        locality,conversion_factor,wage_index,effective_date,end_date
        NATIONAL,50.0000,1.0000,2026-01-01,2026-06-30
        NATIONAL,40.0000,1.0000,2026-07-01,2026-12-31
      CSV
      assert_equal 2, rows.size
      first, second = rows.sort_by { |r| r[:effective_date] }
      assert_equal Date.new(CY, 1, 1), first[:effective_date]
      assert_equal Date.new(CY, 6, 30), first[:end_date]
      assert_equal BigDecimal("50.0000"), first[:conversion_factor]
      assert_equal Date.new(CY, 7, 1), second[:effective_date]
      assert_equal Date.new(CY, 12, 31), second[:end_date]
      assert_equal BigDecimal("40.0000"), second[:conversion_factor]
    end

    test "#{name}: blank date cells parse as nil" do
      rows = send(:"#{name}_parse", <<~CSV)
        locality,conversion_factor,wage_index,effective_date,end_date
        NATIONAL,50.0000,1.0000,,2026-06-30
        NATIONAL,40.0000,1.0000,2026-07-01,
        01,45.0000,1.0000,,
      CSV
      by_cf = rows.index_by { |r| r[:conversion_factor] }
      assert_nil by_cf[BigDecimal("50.0000")][:effective_date]
      assert_equal Date.new(CY, 6, 30), by_cf[BigDecimal("50.0000")][:end_date]
      assert_equal Date.new(CY, 7, 1), by_cf[BigDecimal("40.0000")][:effective_date]
      assert_nil by_cf[BigDecimal("40.0000")][:end_date]
      assert_nil by_cf[BigDecimal("45.0000")][:effective_date]
      assert_nil by_cf[BigDecimal("45.0000")][:end_date]
    end

    test "#{name}: only one optional date column present still yields both keys" do
      rows = send(:"#{name}_parse", <<~CSV)
        locality,conversion_factor,wage_index,effective_date
        NATIONAL,40.0000,1.0000,2026-07-01
      CSV
      assert_equal Date.new(CY, 7, 1), rows.first[:effective_date]
      assert rows.first.key?(:end_date)
      assert_nil rows.first[:end_date]
    end

    {
      "an impossible date" => "2026-13-01",
      "a non-ISO date" => "07/01/2026",
      "free text" => "July 1"
    }.each do |label, bad|
      test "#{name}: #{label} in effective_date raises MalformedFileError" do
        error_class = parser_name.constantize::MalformedFileError
        assert_raises(error_class) do
          send(:"#{name}_parse", <<~CSV)
            locality,conversion_factor,wage_index,effective_date,end_date
            NATIONAL,40.0000,1.0000,#{bad},2026-12-31
          CSV
        end
      end

      test "#{name}: #{label} in end_date raises MalformedFileError" do
        error_class = parser_name.constantize::MalformedFileError
        assert_raises(error_class) do
          send(:"#{name}_parse", <<~CSV)
            locality,conversion_factor,wage_index,effective_date,end_date
            NATIONAL,40.0000,1.0000,2026-07-01,#{bad}
          CSV
        end
      end
    end

    test "#{name}: effective_date outside calendar_year raises MalformedFileError" do
      assert_raises(parser_name.constantize::MalformedFileError) do
        send(:"#{name}_parse", <<~CSV)
          locality,conversion_factor,wage_index,effective_date,end_date
          NATIONAL,40.0000,1.0000,2025-12-31,2026-06-30
        CSV
      end
    end

    test "#{name}: end_date outside calendar_year raises MalformedFileError" do
      assert_raises(parser_name.constantize::MalformedFileError) do
        send(:"#{name}_parse", <<~CSV)
          locality,conversion_factor,wage_index,effective_date,end_date
          NATIONAL,40.0000,1.0000,2026-07-01,2027-01-01
        CSV
      end
    end

    test "#{name}: end_date before effective_date raises MalformedFileError" do
      assert_raises(parser_name.constantize::MalformedFileError) do
        send(:"#{name}_parse", <<~CSV)
          locality,conversion_factor,wage_index,effective_date,end_date
          NATIONAL,40.0000,1.0000,2026-07-01,2026-06-30
        CSV
      end
    end

    # -- Round 2: header strictness (#352) --------------------------------
    # Allowed columns (after stripping surrounding whitespace,
    # case-sensitive): locality, conversion_factor, wage_index,
    # effective_date, end_date. Anything else is a malformed file, so a
    # misspelt date column can never silently drop a period.

    %w[Effective_Date start_date End_Date].each do |bad_header|
      test "#{name}: unknown header #{bad_header} raises MalformedFileError" do
        assert_raises(parser_name.constantize::MalformedFileError) do
          parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
            locality,conversion_factor,wage_index,#{bad_header}
            NATIONAL,40.0000,1.0000,2031-07-01
          CSV
        end
      end
    end

    test "#{name}: date headers padded with whitespace are accepted and read" do
      csv = "locality,conversion_factor,wage_index, effective_date,end_date \n" \
            "NATIONAL,40.0000,1.0000,2031-07-01,2031-12-31\n"
      rows = parser_name.constantize.parse_conversion_factors(csv, calendar_year: 2031)
      assert_equal 1, rows.size
      assert_equal Date.new(2031, 7, 1), rows.first[:effective_date]
      assert_equal Date.new(2031, 12, 31), rows.first[:end_date]
      assert_equal BigDecimal("40.0000"), rows.first[:conversion_factor]
    end

    test "#{name}: a data row with more cells than headers raises MalformedFileError" do
      assert_raises(parser_name.constantize::MalformedFileError) do
        parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
          locality,conversion_factor,wage_index,effective_date
          NATIONAL,40.0000,1.0000,2031-07-01,2031-12-31
        CSV
      end
    end

    test "#{name}: three-column file still parses under the strict header check" do
      rows = parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
        locality,conversion_factor,wage_index
        NATIONAL,50.0000,1.0000
      CSV
      assert_equal 1, rows.size
      assert_equal BigDecimal("50.0000"), rows.first[:conversion_factor]
      assert_nil rows.first[:effective_date]
      assert_nil rows.first[:end_date]
    end

    # -- Round 3: rows that would silently become whole-year rows (#352) --

    test "#{name}: a row with only date cells (locality, CF and wage blank) raises MalformedFileError" do
      assert_raises(parser_name.constantize::MalformedFileError) do
        parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
          locality,conversion_factor,wage_index,effective_date,end_date
          NATIONAL,50.0000,1.0000,2031-01-01,2031-06-30
          ,,,2031-07-01,2031-12-31
        CSV
      end
    end

    test "#{name}: a row with only an effective_date cell raises MalformedFileError" do
      assert_raises(parser_name.constantize::MalformedFileError) do
        parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
          locality,conversion_factor,wage_index,effective_date,end_date
          ,,,2031-07-01,
        CSV
      end
    end

    test "#{name}: a row with only an end_date cell raises MalformedFileError" do
      assert_raises(parser_name.constantize::MalformedFileError) do
        parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
          locality,conversion_factor,wage_index,effective_date,end_date
          ,,,,2031-06-30
        CSV
      end
    end

    test "#{name} (control): a fully blank row is still skipped" do
      rows = parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
        locality,conversion_factor,wage_index,effective_date,end_date
        NATIONAL,50.0000,1.0000,,
        ,,,,
      CSV
      assert_equal 1, rows.size
      assert_equal BigDecimal("50.0000"), rows.first[:conversion_factor]
    end

    test "#{name}: a data row with fewer cells than headers raises MalformedFileError" do
      assert_raises(parser_name.constantize::MalformedFileError) do
        parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
          locality,conversion_factor,wage_index,effective_date,end_date
          NATIONAL,50,1
        CSV
      end
    end

    test "#{name}: a short row after a full row raises MalformedFileError" do
      assert_raises(parser_name.constantize::MalformedFileError) do
        parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
          locality,conversion_factor,wage_index,effective_date,end_date
          NATIONAL,50.0000,1.0000,2031-01-01,2031-06-30
          NATIONAL,40.0000,1.0000,2031-07-01
        CSV
      end
    end

    test "#{name} (control): all cells present with empty date cells is a whole-year row" do
      rows = parser_name.constantize.parse_conversion_factors(<<~CSV, calendar_year: 2031)
        locality,conversion_factor,wage_index,effective_date,end_date
        NATIONAL,50,1,,
      CSV
      assert_equal 1, rows.size
      assert_equal BigDecimal("50"), rows.first[:conversion_factor]
      assert_nil rows.first[:effective_date]
      assert_nil rows.first[:end_date]
    end
  end
end
