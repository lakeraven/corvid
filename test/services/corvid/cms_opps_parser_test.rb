# frozen_string_literal: true

require "test_helper"

class Corvid::CmsOppsParserTest < ActiveSupport::TestCase
  APC_CSV = <<~CSV
    apc_code,relative_weight,description
    5071,25.4378,"Level 1 Excision/ Biopsy/ Incision and Drainage"
    5072,46.0916,"Level 2 Excision/ Biopsy/ Incision and Drainage"
  CSV

  CF_CSV = <<~CSV
    locality,conversion_factor,wage_index
    NATIONAL,89.169,1.0000
    01,89.169,1.0853
  CSV

  test "parse_apc_weights returns one entry per row with calendar_year stamped in" do
    rows = Corvid::CmsOppsParser.parse_apc_weights(APC_CSV, calendar_year: 2026)
    assert_equal 2, rows.size
    row = rows.find { |r| r[:apc_code] == "5071" }
    assert_equal 2026, row[:calendar_year]
    assert_equal BigDecimal("25.4378"), row[:relative_weight]
  end

  test "parse_conversion_factors returns one entry per locality" do
    rows = Corvid::CmsOppsParser.parse_conversion_factors(CF_CSV, calendar_year: 2026)
    assert_equal 2, rows.size
    national = rows.find { |r| r[:locality] == "NATIONAL" }
    assert_equal BigDecimal("89.169"), national[:conversion_factor]
  end

  test "release_label flows through to parsed rows" do
    rows = Corvid::CmsOppsParser.parse_apc_weights(APC_CSV, calendar_year: 2026, release_label: "cms_cy2026_final_rule")
    assert_equal "cms_cy2026_final_rule", rows.first[:release_label]
  end

  test "parse_apc_weights raises on missing required columns" do
    assert_raises(Corvid::CmsOppsParser::MalformedFileError) do
      Corvid::CmsOppsParser.parse_apc_weights("apc_code\n5071\n", calendar_year: 2026)
    end
  end

  # #370: the canonical CF shape is `locality,conversion_factor`. The wage
  # index comes from IppsHospitalRate (#369), so the CF row carries none.
  CF_ROW_KEYS = %i[calendar_year locality conversion_factor release_label].freeze

  test "parse_conversion_factors raises when the conversion_factor header is missing" do
    assert_raises(Corvid::CmsOppsParser::MalformedFileError) do
      Corvid::CmsOppsParser.parse_conversion_factors("locality,wage_index\nNATIONAL,1.0\n", calendar_year: 2026)
    end
  end

  test "parse_conversion_factors raises when the locality header is missing" do
    assert_raises(Corvid::CmsOppsParser::MalformedFileError) do
      Corvid::CmsOppsParser.parse_conversion_factors("conversion_factor\n89.169\n", calendar_year: 2026)
    end
  end

  test "parse_conversion_factors accepts the two-column canonical shape with exactly the CF keys" do
    csv = <<~CSV
      locality,conversion_factor
      NATIONAL,89.169
      01,89.169
    CSV
    rows = Corvid::CmsOppsParser.parse_conversion_factors(csv, calendar_year: 2026, release_label: "synthetic_cf")
    assert_equal 2, rows.size
    rows.each { |row| assert_equal CF_ROW_KEYS.sort, row.keys.sort }
    national = rows.find { |r| r[:locality] == "NATIONAL" }
    assert_equal 2026, national[:calendar_year]
    assert_equal BigDecimal("89.169"), national[:conversion_factor]
    assert_equal "synthetic_cf", national[:release_label]
  end

  test "parse_conversion_factors reads the legacy three-column shape and drops wage_index" do
    rows = Corvid::CmsOppsParser.parse_conversion_factors(CF_CSV, calendar_year: 2026, release_label: "legacy")
    assert_equal 2, rows.size
    rows.each do |row|
      assert_equal CF_ROW_KEYS.sort, row.keys.sort
      refute row.key?(:wage_index), "the legacy wage_index column must not reach the CF row"
    end
  end

  test "parse_conversion_factors ignores a non-numeric value in the legacy wage_index column" do
    csv = <<~CSV
      locality,conversion_factor,wage_index
      NATIONAL,89.169,xyz
    CSV
    rows = Corvid::CmsOppsParser.parse_conversion_factors(csv, calendar_year: 2026)
    assert_equal 1, rows.size
    assert_equal BigDecimal("89.169"), rows[0][:conversion_factor]
    refute rows[0].key?(:wage_index)
  end

  test "parse_conversion_factors skips a row with blank locality and CF even when legacy wage_index is set" do
    csv = <<~CSV
      locality,conversion_factor,wage_index
      NATIONAL,89.169,1.0
      ,,1.0
    CSV
    rows = Corvid::CmsOppsParser.parse_conversion_factors(csv, calendar_year: 2026)
    assert_equal [ "NATIONAL" ], rows.map { |r| r[:locality] }
  end

  test "parse_conversion_factors still raises on a non-numeric conversion_factor" do
    csv = <<~CSV
      locality,conversion_factor
      NATIONAL,abc
    CSV
    err = assert_raises(Corvid::CmsOppsParser::MalformedFileError) do
      Corvid::CmsOppsParser.parse_conversion_factors(csv, calendar_year: 2026)
    end
    assert_match(/conversion_factor=\"abc\"/, err.message)
  end
end
