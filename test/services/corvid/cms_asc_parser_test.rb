# frozen_string_literal: true

require "test_helper"

class Corvid::CmsAscParserTest < ActiveSupport::TestCase
  # -- HCPCS rates -----------------------------------------------------------

  test "parse_hcpcs_rates returns rows with strict decimal weights" do
    csv = <<~CSV
      hcpcs_code,payment_indicator,payment_weight
      0101T,R2,2.4065
      0102T,G2,29.2047
    CSV
    rows = Corvid::CmsAscParser.parse_hcpcs_rates(csv, calendar_year: 2026, release_label: "test")
    assert_equal 2, rows.size
    assert_equal "0101T", rows[0][:hcpcs_code]
    assert_equal "R2", rows[0][:payment_indicator]
    assert_in_delta 2.4065, rows[0][:payment_weight].to_f, 0.0001
    assert_equal 2026, rows[0][:calendar_year]
    assert_equal "test", rows[0][:release_label]
  end

  test "parse_hcpcs_rates raises on non-numeric weight (would silently become 0.0 via to_f)" do
    csv = <<~CSV
      hcpcs_code,payment_indicator,payment_weight
      0101T,R2,abc
    CSV
    err = assert_raises(Corvid::CmsAscParser::MalformedFileError) do
      Corvid::CmsAscParser.parse_hcpcs_rates(csv, calendar_year: 2026)
    end
    assert_match(/payment_weight=\"abc\"/, err.message)
  end

  test "parse_hcpcs_rates raises on letter-O-as-zero corruption (\"12O.34\")" do
    csv = <<~CSV
      hcpcs_code,payment_indicator,payment_weight
      0101T,R2,12O.34
    CSV
    assert_raises(Corvid::CmsAscParser::MalformedFileError) do
      Corvid::CmsAscParser.parse_hcpcs_rates(csv, calendar_year: 2026)
    end
  end

  test "parse_hcpcs_rates strips BOM and comment lines" do
    csv = "\xEF\xBB\xBF" + <<~CSV
      # release_label: cms_asc_cy2026_final_rule
      hcpcs_code,payment_indicator,payment_weight
      0101T,R2,2.4065
    CSV
    rows = Corvid::CmsAscParser.parse_hcpcs_rates(csv, calendar_year: 2026)
    assert_equal 1, rows.size
  end

  test "parse_hcpcs_rates raises when required column missing" do
    csv = "hcpcs_code\n0101T\n"
    assert_raises(Corvid::CmsAscParser::MalformedFileError) do
      Corvid::CmsAscParser.parse_hcpcs_rates(csv, calendar_year: 2026)
    end
  end

  # -- Conversion factors ----------------------------------------------------

  # #370: the canonical CF shape is `locality,conversion_factor`. The wage
  # index comes from IppsHospitalRate (#369), so the CF row carries none.
  CF_ROW_KEYS = %i[calendar_year locality conversion_factor release_label].freeze

  test "parse_conversion_factors returns rows with strict decimal" do
    csv = <<~CSV
      locality,conversion_factor,wage_index
      NATIONAL,56.3220,1.0000
    CSV
    rows = Corvid::CmsAscParser.parse_conversion_factors(csv, calendar_year: 2026, release_label: "test")
    assert_equal 1, rows.size
    assert_in_delta 56.3220, rows[0][:conversion_factor].to_f, 0.0001
  end

  test "parse_conversion_factors accepts the two-column canonical shape with exactly the CF keys" do
    csv = <<~CSV
      locality,conversion_factor
      NATIONAL,56.3220
      01,56.3220
    CSV
    rows = Corvid::CmsAscParser.parse_conversion_factors(csv, calendar_year: 2026, release_label: "synthetic_cf")
    assert_equal 2, rows.size
    rows.each { |row| assert_equal CF_ROW_KEYS.sort, row.keys.sort }
    national = rows.find { |r| r[:locality] == "NATIONAL" }
    assert_equal 2026, national[:calendar_year]
    assert_equal BigDecimal("56.3220"), national[:conversion_factor]
    assert_equal "synthetic_cf", national[:release_label]
  end

  test "parse_conversion_factors reads the legacy three-column shape and drops wage_index" do
    csv = <<~CSV
      locality,conversion_factor,wage_index
      NATIONAL,56.3220,1.0000
    CSV
    rows = Corvid::CmsAscParser.parse_conversion_factors(csv, calendar_year: 2026, release_label: "legacy")
    assert_equal 1, rows.size
    assert_equal CF_ROW_KEYS.sort, rows[0].keys.sort
    refute rows[0].key?(:wage_index), "the legacy wage_index column must not reach the CF row"
    assert_equal BigDecimal("56.3220"), rows[0][:conversion_factor]
  end

  test "parse_conversion_factors raises on non-numeric CF (silent 0.0 via to_f would zero-out every ASC rate)" do
    csv = <<~CSV
      locality,conversion_factor,wage_index
      NATIONAL,abc,1.0
    CSV
    err = assert_raises(Corvid::CmsAscParser::MalformedFileError) do
      Corvid::CmsAscParser.parse_conversion_factors(csv, calendar_year: 2026)
    end
    assert_match(/conversion_factor=\"abc\"/, err.message)
  end

  test "parse_conversion_factors raises on non-numeric CF in the two-column shape" do
    csv = <<~CSV
      locality,conversion_factor
      NATIONAL,abc
    CSV
    err = assert_raises(Corvid::CmsAscParser::MalformedFileError) do
      Corvid::CmsAscParser.parse_conversion_factors(csv, calendar_year: 2026)
    end
    assert_match(/conversion_factor=\"abc\"/, err.message)
  end

  test "parse_conversion_factors ignores a non-numeric value in the legacy wage_index column" do
    csv = <<~CSV
      locality,conversion_factor,wage_index
      NATIONAL,56.322,xyz
    CSV
    rows = Corvid::CmsAscParser.parse_conversion_factors(csv, calendar_year: 2026)
    assert_equal 1, rows.size
    assert_equal BigDecimal("56.322"), rows[0][:conversion_factor]
    refute rows[0].key?(:wage_index)
  end

  test "parse_conversion_factors skips a row with blank locality and CF even when legacy wage_index is set" do
    csv = <<~CSV
      locality,conversion_factor,wage_index
      NATIONAL,56.322,1.0
      ,,1.0
    CSV
    rows = Corvid::CmsAscParser.parse_conversion_factors(csv, calendar_year: 2026)
    assert_equal [ "NATIONAL" ], rows.map { |r| r[:locality] }
  end

  test "parse_conversion_factors still raises when the conversion_factor header is missing" do
    assert_raises(Corvid::CmsAscParser::MalformedFileError) do
      Corvid::CmsAscParser.parse_conversion_factors("locality,wage_index\nNATIONAL,1.0\n", calendar_year: 2026)
    end
  end

  test "parse_conversion_factors still raises when the locality header is missing" do
    assert_raises(Corvid::CmsAscParser::MalformedFileError) do
      Corvid::CmsAscParser.parse_conversion_factors("conversion_factor\n56.322\n", calendar_year: 2026)
    end
  end
end
