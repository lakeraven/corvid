# frozen_string_literal: true

require "test_helper"
require "bigdecimal"
require "pathname"

class Corvid::ChsTrdNormalizerTest < ActiveSupport::TestCase
  CANONICAL_CSV = <<~CSV
    document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
    1234567,12345,ACME REGIONAL HOSPITAL,99213,2024-06-15,180.00
    1234568,12346,BETA CLINIC,99214,2024-06-16,250.50
  CSV

  test "clean canonical CSV returns all rows and no rejects" do
    result = Corvid::ChsTrdNormalizer.normalize(CANONICAL_CSV)
    assert_equal 2, result[:rows].size
    assert_empty result[:rejects]
    assert_empty result[:skipped]

    first = result[:rows][0]
    assert_equal "1234567", first[:document_number]
    assert_equal "12345", first[:patient_dfn]
    assert_equal "ACME REGIONAL HOSPITAL", first[:vendor_name]
    assert_equal "99213", first[:procedure_code]
    assert_equal "2024-06-15", first[:service_date]
    assert_equal BigDecimal("180.00"), first[:paid_amount]
    assert_equal 18_000, first[:paid_amount_cents]
    assert_kind_of Integer, first[:paid_amount_cents]

    second = result[:rows][1]
    assert_equal 25_050, second[:paid_amount_cents]
  end

  test "missing required header raises ArgumentError" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date
      1234567,ACME,99213,2024-06-15
    CSV
    assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
  end

  test "missing required header error does not include first-line data values" do
    csv = "1234567,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00\n"
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
    refute_match(/ZEPHYR/i, error.message)
    refute_match(/1234567/, error.message)
  end

  test "input with only blank and banner lines raises ArgumentError" do
    csv = <<~CSV
      DOCUMENT TRANSACTION REPORT          PAGE 1

      Press RETURN to continue
    CSV
    assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
  end

  test "empty string input raises ArgumentError" do
    assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize("")
    end
  end

  test "row missing required field is rejected with reason and line number" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      ,ACME REGIONAL,99213,2024-06-15,100.00
      1234568,,99214,2024-06-16,150.00
      1234569,GOOD ROW,99215,2024-06-17,200.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal "1234569", result[:rows][0][:document_number]
    assert_equal 2, result[:rejects].size

    line1_reject = result[:rejects].find { |r| r[:line] == 2 }
    assert_match(/document_number/, line1_reject[:reason])
    refute_match(/ACME REGIONAL/, line1_reject[:reason])

    line2_reject = result[:rejects].find { |r| r[:line] == 3 }
    assert_match(/vendor_name/, line2_reject[:reason])
    refute_match(/1234568/, line2_reject[:reason])
  end

  test "malformed service_date is rejected" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234567,ACME,99213,NOT-A-DATE,100.00
      1234568,GOOD,99214,2024-06-16,150.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal "1234568", result[:rows][0][:document_number]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects][0][:line]
    assert_match(/service_date/, result[:rejects][0][:reason])
    refute_match(/NOT-A-DATE/, result[:rejects][0][:reason])
  end

  test "malformed paid_amount is rejected" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234567,ACME,99213,2024-06-15,not-a-number
      1234568,GOOD,99214,2024-06-16,150.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal "1234568", result[:rows][0][:document_number]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects][0][:line]
    assert_match(/paid_amount/, result[:rejects][0][:reason])
    refute_match(/not-a-number/, result[:rejects][0][:reason])
  end

  test "optional columns absent: row included, optional fields nil" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234567,ACME REGIONAL,99213,2024-06-15,180.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    row = result[:rows][0]
    assert_nil row[:patient_dfn]
    assert_nil row[:place_of_service]
    assert_nil row[:modifiers]
    assert_nil row[:drg]
    assert_nil row[:apc]
    assert_nil row[:facility_zip]
  end

  test "optional columns present pass through to output row" do
    csv = <<~CSV
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount,place_of_service,modifiers,drg,apc,facility_zip
      1234567,12345,ACME REGIONAL,99213,2024-06-15,180.00,11,25,470,5071,98990
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    row = result[:rows][0]
    assert_equal "11", row[:place_of_service]
    assert_equal "25", row[:modifiers]
    assert_equal "470", row[:drg]
    assert_equal "5071", row[:apc]
    assert_equal "98990", row[:facility_zip]
  end

  test "accepts IO input as well as String" do
    io = StringIO.new(CANONICAL_CSV)
    result = Corvid::ChsTrdNormalizer.normalize(io)
    assert_equal 2, result[:rows].size
    assert_empty result[:rejects]
  end

  test "accepts Pathname input" do
    Dir.mktmpdir do |dir|
      path = Pathname.new(File.join(dir, "synthetic_trd.csv"))
      path.write(CANONICAL_CSV)
      result = Corvid::ChsTrdNormalizer.normalize(path)
      assert_equal 2, result[:rows].size
      assert_empty result[:rejects]
    end
  end

  test "strips whitespace from required string fields" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
        1234567  ,  ACME REGIONAL  ,  99213  ,2024-06-15,180.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    row = result[:rows][0]
    assert_equal "1234567", row[:document_number]
    assert_equal "ACME REGIONAL", row[:vendor_name]
    assert_equal "99213", row[:procedure_code]
  end

  test "strips UTF-8 BOM from string input" do
    csv = "\xEF\xBB\xBF" + CANONICAL_CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 2, result[:rows].size
    assert_empty result[:rejects]
  end

  test "strips UTF-8 BOM from binary-mode IO input" do
    io = StringIO.new(("\xEF\xBB\xBF" + CANONICAL_CSV).b)
    result = Corvid::ChsTrdNormalizer.normalize(io)
    assert_equal 2, result[:rows].size
    assert_empty result[:rejects]
  end

  test "physical line numbers: header is line 1, first data row is line 2" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234567,ACME,99213,NOT-A-DATE,100.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 2, result[:rejects].sole[:line]
  end

  test "blank and form-feed-only lines are skipped" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234567,ACME,99213,2024-06-15,100.00

      \f
      1234568,BETA,99214,2024-06-16,150.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 2, result[:rows].size
    assert_empty result[:rejects]
    blank_skips = result[:skipped].select { |s| s[:kind] == :blank }
    assert_equal [ 3, 4 ], blank_skips.map { |s| s[:line] }.sort
  end

  test "page-break and press-return banners are skipped" do
    csv = <<~CSV
      DOCUMENT TRANSACTION REPORT          PAGE 1
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234567,ACME,99213,2024-06-15,100.00
      \fCHS DOCUMENT TRANSACTION REPORT   PAGE 2
      Press ENTER to continue
      1234568,BETA,99214,2024-06-16,150.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 2, result[:rows].size
    assert_empty result[:rejects]
    assert_equal(
      [
        { line: 1, kind: :banner },
        { line: 4, kind: :banner },
        { line: 5, kind: :banner }
      ],
      result[:skipped].select { |s| s[:kind] == :banner }.sort_by { |s| s[:line] }
    )
  end

  test "repeated header after first header is skipped" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234567,ACME,99213,2024-06-15,100.00
      Document_Number , VENDOR_NAME , Procedure_Code , Service_Date , Paid_Amount
      1234568,BETA,99214,2024-06-16,150.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 2, result[:rows].size
    assert_empty result[:rejects]
    header_skip = result[:skipped].find { |s| s[:kind] == :header }
    assert_equal 3, header_skip[:line]
  end

  test "totals lines with empty vendor procedure and service date are skipped" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234567,ACME,99213,2024-06-15,100.00
      GRAND TOTAL,,,,1234.56
      subtotal,,,,99.00
      TOTAL,,,,50.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    totals = result[:skipped].select { |s| s[:kind] == :totals }.sort_by { |s| s[:line] }
    assert_equal [ 3, 4, 5 ], totals.map { |s| s[:line] }
  end

  test "unrecognized non-banner line without comma is rejected" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      REPORT RUN BY SYNTHETIC CLERK
      1234567,ACME,99213,2024-06-15,100.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects][0][:line]
    assert_match(/unrecognized/i, result[:rejects][0][:reason])
    refute_match(/SYNTHETIC CLERK/, result[:rejects][0][:reason])
  end

  test "totals-shaped line with data in vendor procedure or date is rejected not skipped" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      TOTAL,ZEPHYR TEST HOSPITAL,99213,2024-06-15,10.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects][0][:line]
    refute result[:skipped].any? { |s| s[:kind] == :totals }
    refute_match(/ZEPHYR/, result[:rejects][0][:reason])
  end

  test "malformed CSV quoting rejects line and continues with following rows" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234570,"ZEPHYR TEST HOSPITAL,99213,2024-06-15,10.00
      1234571,QUILLBY SYNTHETIC CLINIC,99213,2024-06-16,20.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal "1234571", result[:rows][0][:document_number]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects][0][:line]
    assert_match(/malformed/i, result[:rejects][0][:reason])
    refute_match(/ZEPHYR/, result[:rejects][0][:reason])
  end

  test "row with wrong field count versus header is rejected" do
    csv = <<~CSV
      document_number,vendor_name,procedure_code,service_date,paid_amount
      1234567,ACME,99213,2024-06-15
      1234568,BETA,99214,2024-06-16,150.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects][0][:line]
  end

  test "paid_amount_cents parses accepted money shapes as integers" do
    cases = {
      "180.00" => 18_000,
      "180" => 18_000,
      "180.5" => 18_050,
      "$1,234.56" => 123_456,
      "0.00" => 0,
      "0.50" => 50
    }
    cases.each do |amount, expected_cents|
      csv = <<~CSV
        document_number,vendor_name,procedure_code,service_date,paid_amount
        1234567,ACME,99213,2024-06-15,"#{amount}"
      CSV
      result = Corvid::ChsTrdNormalizer.normalize(csv)
      assert_empty result[:rejects], "expected no reject for paid_amount #{amount.inspect}"
      row = result[:rows].sole
      assert_equal expected_cents, row[:paid_amount_cents], "cents for #{amount.inspect}"
      assert_equal BigDecimal(expected_cents) / 100, row[:paid_amount]
      assert_kind_of Integer, row[:paid_amount_cents]
    end
  end

  test "invalid paid_amount shapes are rejected with reason mentioning paid_amount" do
    invalid = [ "1,80.00", "12.345", "-10.00", "(10.00)", "1e3", "NaN", "Infinity", ".50", "" ]
    invalid.each do |amount|
      csv = <<~CSV
        document_number,vendor_name,procedure_code,service_date,paid_amount
        1234567,ACME,99213,2024-06-15,"#{amount}"
      CSV
      result = Corvid::ChsTrdNormalizer.normalize(csv)
      assert_empty result[:rows], "expected reject for #{amount.inspect}"
      assert_equal 1, result[:rejects].size
      assert_match(/paid_amount/, result[:rejects][0][:reason])
      refute_includes result[:rejects][0][:reason], amount unless amount.empty?
    end
  end

  test "procedure_code must be exactly five alphanumeric characters" do
    accepted = { "99213" => "99213", "J1885" => "J1885", "g0008" => "G0008" }
    accepted.each do |raw, expected|
      csv = <<~CSV
        document_number,vendor_name,procedure_code,service_date,paid_amount
        1234567,ACME,#{raw},2024-06-15,100.00
      CSV
      result = Corvid::ChsTrdNormalizer.normalize(csv)
      assert_empty result[:rejects], "expected accept for procedure #{raw.inspect}"
      assert_equal expected, result[:rows].sole[:procedure_code]
    end

    %w[99213-25 9921 992133].each do |bad_code|
      csv = <<~CSV
        document_number,vendor_name,procedure_code,service_date,paid_amount
        1234567,ACME,#{bad_code},2024-06-15,100.00
      CSV
      result = Corvid::ChsTrdNormalizer.normalize(csv)
      assert_empty result[:rows]
      assert_match(/procedure_code/, result[:rejects].sole[:reason])
      refute_includes result[:rejects].sole[:reason], bad_code
    end
  end

  test "patient_dfn when present must be digits only; blank becomes nil" do
    csv_blank = <<~CSV
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
      1234567,,ACME,99213,2024-06-15,100.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv_blank)
    assert_empty result[:rejects]
    assert_nil result[:rows].sole[:patient_dfn]

    csv_bad = <<~CSV
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
      1234567,DFN-12A,ACME,99213,2024-06-15,100.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv_bad)
    assert_empty result[:rows]
    assert_match(/patient_dfn/, result[:rejects].sole[:reason])
    refute_match(/DFN-12A/, result[:rejects].sole[:reason])
  end

  test "service_date rejects non-ISO and invalid calendar dates" do
    %w[06/15/2024 2024-02-30].each do |bad_date|
      csv = <<~CSV
        document_number,vendor_name,procedure_code,service_date,paid_amount
        1234567,ACME,99213,#{bad_date},100.00
      CSV
      result = Corvid::ChsTrdNormalizer.normalize(csv)
      assert_empty result[:rows]
      assert_match(/service_date/, result[:rejects].sole[:reason])
      refute_includes result[:rejects].sole[:reason], bad_date
    end
  end

  test "print-to-file style multi-page synthetic TRD" do
    csv = <<~CSV
      DOCUMENT TRANSACTION REPORT          PAGE 1

      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
      9001001,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00
      9001002,10002,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,250.50
      \fCHS DOCUMENT TRANSACTION REPORT   PAGE 2
      Press RETURN to continue
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
      9001003,10003,ZEPHYR TEST HOSPITAL,J1885,2024-06-17,"$1,234.56"
      9001004,,BETA SYNTHETIC LAB,g0008,2024-06-18,99.00
      SUBTOTAL,,,,,1764.06

      GRAND TOTAL,,,,,1764.06
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 4, result[:rows].size
    assert_empty result[:rejects]
    assert_equal(
      %w[9001001 9001002 9001003 9001004],
      result[:rows].map { |r| r[:document_number] }
    )
    assert_equal 123_456, result[:rows][2][:paid_amount_cents]
    assert_equal "G0008", result[:rows][3][:procedure_code]

    expected_skips = [
      { line: 1, kind: :banner },
      { line: 2, kind: :blank },
      { line: 6, kind: :banner },
      { line: 7, kind: :banner },
      { line: 8, kind: :header },
      { line: 11, kind: :totals },
      { line: 12, kind: :blank },
      { line: 13, kind: :totals }
    ]
    assert_equal expected_skips, result[:skipped].sort_by { |s| s[:line] }
  end

  H = "document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount"

  test "vendor name containing press return words on a comma-separated row is accepted not a banner" do
    csv = "#{H}\n1234567,10001,PRESS ENTER TO CONTINUE CLINIC,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal "PRESS ENTER TO CONTINUE CLINIC", result[:rows].sole[:vendor_name]
    assert_empty result[:rejects]
    assert_empty result[:skipped]
  end

  test "press return banner text appended to a CSV field rejects the row as malformed paid_amount" do
    csv = "#{H}\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00 Press RETURN to continue\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_empty result[:skipped]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    assert_match(/paid_amount/, result[:rejects].sole[:reason])
    refute_match(/Press RETURN/i, result[:rejects].sole[:reason])
  end

  test "CR-only line endings leave no usable header and raise ArgumentError without data leakage" do
    csv = "#{H}\r1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\r1234568,10002,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,50.00\r"
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
    refute_match(/ZEPHYR/i, error.message)
    refute_match(/1234567/, error.message)
  end

  test "stray carriage return joining two data rows rejects merged line and keeps following row" do
    csv = "#{H}\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\r1234568,10002,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,50.00\n1234569,10003,BETA SYNTHETIC LAB,99215,2024-06-17,75.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal "1234569", result[:rows].sole[:document_number]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    assert_match(/carriage return/i, result[:rejects].sole[:reason])
    refute_match(/ZEPHYR/i, result[:rejects].sole[:reason])
    refute_match(/QUILLBY/i, result[:rejects].sole[:reason])
  end

  test "CRLF line endings are accepted" do
    csv = "#{H}\r\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\r\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    assert_equal "ZEPHYR TEST HOSPITAL", result[:rows].sole[:vendor_name]
  end

  test "duplicate header column names raise ArgumentError without row data in message" do
    csv = "document_number,vendor_name,procedure_code,service_date,paid_amount,paid_amount\n1234567,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00,999.99\n"
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
    assert_match(/duplicate/i, error.message)
    assert_match(/paid_amount/, error.message)
    refute_match(/ZEPHYR/i, error.message)
    refute_match(/999\.99/, error.message)
  end

  test "duplicate header column names after stripping raise ArgumentError" do
    csv = "document_number, document_number ,vendor_name,procedure_code,service_date,paid_amount\n1234567,12345,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
    assert_match(/duplicate/i, error.message)
    assert_match(/document_number/, error.message)
    refute_match(/ZEPHYR/i, error.message)
    refute_match(/12345/, error.message)
  end

  test "document_number of only Unicode no-break space is rejected as missing" do
    nbsp = "\u00A0"
    csv = "#{H}\n#{nbsp},10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    assert_match(/document_number/, result[:rejects].sole[:reason])
    refute_includes result[:rejects].sole[:reason], nbsp
  end

  test "vendor_name of only zero-width space is rejected as missing" do
    zws = "\u200B"
    csv = "#{H}\n1234567,10001,#{zws},99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_match(/vendor_name/, result[:rejects].sole[:reason])
    refute_includes result[:rejects].sole[:reason], zws
  end

  test "Unicode no-break space around vendor_name is stripped on accept" do
    nbsp = "\u00A0"
    csv = "#{H}\n1234567,10001,#{nbsp}ZEPHYR TEST HOSPITAL#{nbsp},99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    assert_equal "ZEPHYR TEST HOSPITAL", result[:rows].sole[:vendor_name]
  end

  test "null byte in data line is rejected for control character at line 2" do
    csv = "#{H}\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\0\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    assert_match(/control character/i, result[:rejects].sole[:reason])
    refute_match(/ZEPHYR/i, result[:rejects].sole[:reason])
  end

  test "bell control character in vendor_name is rejected" do
    csv = "#{H}\n1234567,10001,ZEPHYR\u0007 TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_match(/control character/i, result[:rejects].sole[:reason])
    refute_match(/ZEPHYR/i, result[:rejects].sole[:reason])
  end

  test "data row with leading form feed is accepted" do
    csv = "#{H}\n\f1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    assert_equal "1234567", result[:rows].sole[:document_number]
  end

  test "totals-shaped line with patient_dfn set is rejected not skipped" do
    csv = "#{H}\nTOTAL-77,12345,,,,180.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    refute result[:skipped].any? { |s| s[:kind] == :totals }
    refute_match(/12345/, result[:rejects].sole[:reason])
  end

  test "grand total with only first and paid_amount cells is still skipped as totals" do
    csv = "#{H}\nGRAND TOTAL,,,,,1764.06\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_empty result[:rejects]
    totals = result[:skipped].select { |s| s[:kind] == :totals }
    assert_equal 1, totals.size
    assert_equal 2, totals.sole[:line]
  end

  test "procedure_code with eszett is rejected not normalised to SS" do
    csv = "#{H}\n1234567,10001,ZEPHYR TEST HOSPITAL,9921\u00DF,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_match(/procedure_code/, result[:rejects].sole[:reason])
    refute_match(/9921/i, result[:rejects].sole[:reason])
  end

  test "procedure_code with long s is rejected" do
    csv = "#{H}\n1234567,10001,ZEPHYR TEST HOSPITAL,9921\u017F,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_match(/procedure_code/, result[:rejects].sole[:reason])
    refute_includes result[:rejects].sole[:reason], "\u017F"
  end

  test "paid_amount with zero thousands group is rejected" do
    csv = "#{H}\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,\"0,123.00\"\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_match(/paid_amount/, result[:rejects].sole[:reason])
    refute_includes result[:rejects].sole[:reason], "0,123.00"
  end

  test "paid_amount thousands grouping without cents is accepted as whole dollars" do
    csv = "#{H}\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,\"1,000\"\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rejects]
    assert_equal 100_000, result[:rows].sole[:paid_amount_cents]
  end

  test "document_number of only Hangul filler is rejected as missing document_number" do
    hangul_filler = "\u3164"
    csv = "#{H}\n#{hangul_filler},10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    assert_match(/document_number/, result[:rejects].sole[:reason])
    refute_includes result[:rejects].sole[:reason], hangul_filler
  end

  test "vendor_name of only Hangul choseong filler is rejected as missing vendor_name" do
    choseong_filler = "\u115F"
    csv = "#{H}\n1234567,10001,#{choseong_filler},99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_match(/vendor_name/, result[:rejects].sole[:reason])
    refute_includes result[:rejects].sole[:reason], choseong_filler
  end

  test "vendor_name of only halfwidth Hangul filler is rejected as missing vendor_name" do
    halfwidth_filler = "\uFFA0"
    csv = "#{H}\n1234567,10001,#{halfwidth_filler},99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_match(/vendor_name/, result[:rejects].sole[:reason])
    refute_includes result[:rejects].sole[:reason], halfwidth_filler
  end

  test "vendor_name of only combining grapheme joiner is rejected as missing vendor_name" do
    cgj = "\u034F"
    csv = "#{H}\n1234567,10001,#{cgj},99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_match(/vendor_name/, result[:rejects].sole[:reason])
    refute_includes result[:rejects].sole[:reason], cgj
  end

  test "Hangul filler around vendor_name is stripped on accept" do
    hangul_filler = "\u3164"
    csv = "#{H}\n1234567,10001,#{hangul_filler}ZEPHYR TEST HOSPITAL#{hangul_filler},99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    assert_equal "ZEPHYR TEST HOSPITAL", result[:rows].sole[:vendor_name]
  end

  test "C1 control character in vendor_name is rejected at line 2" do
    csv = "#{H}\n1234567,10001,ZEPHYR\u009B TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    assert_match(/control character/i, result[:rejects].sole[:reason])
    refute_match(/ZEPHYR/i, result[:rejects].sole[:reason])
  end

  test "document_number of only C1 next line control is rejected not accepted" do
    nel = "\u0085"
    csv = "#{H}\n#{nel},10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_match(/control character/i, result[:rejects].sole[:reason])
    refute_includes result[:rejects].sole[:reason], nel
  end

  test "wrapped amount plus page token on following line rejects line 3 not skip" do
    csv = "#{H}\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,1\n80.00 PAGE 2\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal 100, result[:rows].sole[:paid_amount_cents]
    assert_equal 1, result[:rejects].size
    assert_equal 3, result[:rejects].sole[:line]
    assert_empty result[:skipped]
    refute_match(/PAGE 2/i, result[:rejects].sole[:reason])
  end

  test "amount on prior row plus press return on next line rejects line 3 not skip" do
    csv = "#{H}\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n80.00 Press RETURN to continue\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_equal 1, result[:rejects].size
    assert_equal 3, result[:rejects].sole[:line]
    assert_empty result[:skipped]
    refute_match(/Press RETURN/i, result[:rejects].sole[:reason])
  end

  test "page token not at end of line with another number is rejected not skipped" do
    csv = "#{H}\nPAGE 2 OF 9\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    assert_empty result[:skipped].select { |s| s[:kind] == :banner }
    refute_match(/PAGE 2 OF 9/, result[:rejects].sole[:reason])
  end

  test "classic document transaction report page banner after header is skipped as banner" do
    csv = "#{H}\nDOCUMENT TRANSACTION REPORT          PAGE 12\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    banner = result[:skipped].find { |s| s[:kind] == :banner }
    assert_equal 2, banner[:line]
  end

  test "form-feed CHS report page banner after header is skipped as banner" do
    csv = "#{H}\n\fCHS DOCUMENT TRANSACTION REPORT   PAGE 3\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    banner = result[:skipped].find { |s| s[:kind] == :banner }
    assert_equal 2, banner[:line]
  end

  test "press return to continue alone after header is skipped as banner" do
    csv = "#{H}\nPress RETURN to continue\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    banner = result[:skipped].find { |s| s[:kind] == :banner }
    assert_equal 2, banner[:line]
  end

  test "press return with exit prompt after header is skipped as banner" do
    csv = "#{H}\nPress RETURN to continue or '^' to exit:\n1234567,10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 1, result[:rows].size
    assert_empty result[:rejects]
    banner = result[:skipped].find { |s| s[:kind] == :banner }
    assert_equal 2, banner[:line]
  end

  test "required text field present only when edge-stripped value contains a letter or number" do
    valid_doc = "1234567"
    valid_vendor = "ZEPHYR TEST HOSPITAL"
    invalid_values = [
      [ "\u2800", "\u2800" ],
      [ "\u0301", "\u0301" ],
      [ "\uE000", "\uE000" ],
      [ "\u0378", "\u0378" ],
      [ "\uFFFC", "\uFFFC" ],
      [ ".", "." ],
      [ "-", "-" ],
      [ "&", "&" ]
    ]

    invalid_values.each do |offending, leak_check|
      csv_doc = "#{H}\n#{offending},10001,#{valid_vendor},99213,2024-06-15,100.00\n"
      result = Corvid::ChsTrdNormalizer.normalize(csv_doc)
      assert_empty result[:rows], "expected reject when document_number is #{offending.inspect}"
      assert_equal 1, result[:rejects].size
      assert_match(/missing required field: document_number/, result[:rejects].sole[:reason])
      refute_includes result[:rejects].sole[:reason], leak_check

      csv_vendor = "#{H}\n#{valid_doc},10001,#{offending},99213,2024-06-15,100.00\n"
      result = Corvid::ChsTrdNormalizer.normalize(csv_vendor)
      assert_empty result[:rows], "expected reject when vendor_name is #{offending.inspect}"
      assert_equal 1, result[:rejects].size
      assert_match(/missing required field: vendor_name/, result[:rejects].sole[:reason])
      refute_includes result[:rejects].sole[:reason], leak_check
    end
  end

  test "document_number D1 and lone zero digit are accepted as present" do
    %w[D1 0].each do |doc|
      csv = "#{H}\n#{doc},10001,ZEPHYR TEST HOSPITAL,99213,2024-06-15,100.00\n"
      result = Corvid::ChsTrdNormalizer.normalize(csv)
      assert_empty result[:rejects], "expected accept for document_number #{doc.inspect}"
      assert_equal doc, result[:rows].sole[:document_number]
    end
  end

  test "vendor_name with ASCII and accented Unicode letters is accepted" do
    vendors = [
      "ZEPHYR TEST HOSPITAL",
      "\u00D1and\u00FA Synthetic Clinic"
    ]
    vendors.each do |vendor|
      csv = "#{H}\n1234567,10001,#{vendor},99213,2024-06-15,100.00\n"
      result = Corvid::ChsTrdNormalizer.normalize(csv)
      assert_empty result[:rejects], "expected accept for vendor_name #{vendor.inspect}"
      assert_equal vendor, result[:rows].sole[:vendor_name]
    end
  end

  test "fullwidth digits on press return line rejects line 2 not skip" do
    fullwidth_123 = "\uFF11\uFF12\uFF13"
    csv = "#{H}\n#{fullwidth_123} press return to continue\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    assert_empty result[:skipped].select { |s| s[:kind] == :banner }
    refute_includes result[:rejects].sole[:reason], fullwidth_123
    refute_match(/press return/i, result[:rejects].sole[:reason])
  end

  test "Arabic-Indic digit before PAGE token rejects line 2 not skip" do
    arabic_one = "\u0661"
    csv = "#{H}\nREPORT #{arabic_one} PAGE 2\n"
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_empty result[:rows]
    assert_equal 1, result[:rejects].size
    assert_equal 2, result[:rejects].sole[:line]
    assert_empty result[:skipped].select { |s| s[:kind] == :banner }
    refute_includes result[:rejects].sole[:reason], arabic_one
    refute_match(/PAGE 2/i, result[:rejects].sole[:reason])
  end

  CONFLICTING_HEADER_REPRO_CSV = <<~CSV
    document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
    1000001,12345,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00
    document_number,paid_amount,vendor_name,procedure_code,service_date,patient_dfn
    1000002,250,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,54321
  CSV

  test "conflicting second header reordered columns raises ArgumentError at physical line" do
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(CONFLICTING_HEADER_REPRO_CSV)
    end
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting second header error message leaks no row or header cell content" do
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(CONFLICTING_HEADER_REPRO_CSV)
    end
    refute_match(/QUILLBY/i, error.message)
    refute_match(/54321/, error.message)
    refute_match(/\b250\b/, error.message)
    refute_includes error.message, "paid_amount,vendor_name"
  end

  test "conflicting header with extra column count raises with line number" do
    csv = <<~CSV
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
      1000001,12345,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount,drg
      1000002,54321,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,250.00,470
    CSV
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting header in different letter case and column order raises" do
    csv = <<~CSV
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
      1000001,12345,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00
      DOCUMENT_NUMBER,PAID_AMOUNT,VENDOR_NAME,PROCEDURE_CODE,SERVICE_DATE,PATIENT_DFN
      1000002,250.00,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,54321
    CSV
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "partial header line naming subset of required columns raises as conflicting header" do
    csv = <<~CSV
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
      1000001,12345,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00
      document_number,vendor_name,x,y,z,w
      1000002,54321,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,250.00
    CSV
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "identical repeated header with different case is still skipped and following rows kept" do
    csv = <<~CSV
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
      1000001,12345,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00
      Document_Number , PATIENT_DFN , VENDOR_NAME , Procedure_Code , Service_Date , Paid_Amount
      1000002,54321,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,250.00
    CSV
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 2, result[:rows].size
    assert_empty result[:rejects]
    header_skip = result[:skipped].find { |s| s[:kind] == :header }
    assert_equal 3, header_skip[:line]
    assert_equal "1000002", result[:rows][1][:document_number]
    assert_equal 25_000, result[:rows][1][:paid_amount_cents]
    assert_equal "54321", result[:rows][1][:patient_dfn]
  end

  test "conflicting header physical line counts blank lines and page banners before it" do
    csv = <<~CSV
      document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount
      1000001,12345,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00

      PAGE 2
      document_number,paid_amount,vendor_name,procedure_code,service_date,patient_dfn
      1000002,250,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,54321
    CSV
    error = assert_raises(ArgumentError) do
      Corvid::ChsTrdNormalizer.normalize(csv)
    end
    assert_equal "CHS TRD CSV has a conflicting header row at line 5", error.message
  end

  RAW_CONFLICT_FIXTURE_L1 = "document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount\n"
  RAW_CONFLICT_FIXTURE_L2 = "1000001,12345,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00\n"
  RAW_CONFLICT_FIXTURE_L4 = "1000002,250,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,54321\n"
  REORDERED_CONFLICTING_HEADER = "document_number,paid_amount,vendor_name,procedure_code,service_date,patient_dfn"

  def raw_conflict_csv(variant)
    (RAW_CONFLICT_FIXTURE_L1 + RAW_CONFLICT_FIXTURE_L2).b + variant.b + RAW_CONFLICT_FIXTURE_L4.b
  end

  test "conflicting header before gates quoted paid_amount cell with trailing space in malformed CSV" do
    variant = "document_number,\"paid_amount\" ,vendor_name,procedure_code,service_date,patient_dfn\n"
    error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(raw_conflict_csv(variant)) }
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting header before gates trailing unmatched double quote on reordered header" do
    variant = "#{REORDERED_CONFLICTING_HEADER}\"\n"
    error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(raw_conflict_csv(variant)) }
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting header before gates embedded carriage return after reordered header" do
    variant = "#{REORDERED_CONFLICTING_HEADER}\r\r\n"
    error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(raw_conflict_csv(variant)) }
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting header before gates null byte after reordered header" do
    variant = "#{REORDERED_CONFLICTING_HEADER}\x00\n"
    error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(raw_conflict_csv(variant)) }
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting header before gates form feed mid reordered header line" do
    variant = "document_number,paid_amount,\fvendor_name,procedure_code,service_date,patient_dfn\n"
    error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(raw_conflict_csv(variant)) }
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting header before gates invalid UTF-8 suffix on reordered header" do
    variant = "#{REORDERED_CONFLICTING_HEADER},caf\xE9\n"
    error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(raw_conflict_csv(variant)) }
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting header before gates comma-free banner-shaped reordered header line" do
    variant = "document_number paid_amount vendor_name procedure_code service_date patient_dfn PAGE 2\n"
    error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(raw_conflict_csv(variant)) }
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting header before gates tab-delimited reordered header" do
    variant = "document_number\tpaid_amount\tvendor_name\tprocedure_code\tservice_date\tpatient_dfn\n"
    error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(raw_conflict_csv(variant)) }
    assert_equal "CHS TRD CSV has a conflicting header row at line 3", error.message
  end

  test "conflicting header raw-gate error messages leak no following row or invalid suffix tokens" do
    variants = [
      "document_number,\"paid_amount\" ,vendor_name,procedure_code,service_date,patient_dfn\n",
      "#{REORDERED_CONFLICTING_HEADER}\"\n",
      "#{REORDERED_CONFLICTING_HEADER}\r\r\n",
      "#{REORDERED_CONFLICTING_HEADER}\x00\n",
      "document_number,paid_amount,\fvendor_name,procedure_code,service_date,patient_dfn\n",
      "#{REORDERED_CONFLICTING_HEADER},caf\xE9\n",
      "document_number paid_amount vendor_name procedure_code service_date patient_dfn PAGE 2\n",
      "document_number\tpaid_amount\tvendor_name\tprocedure_code\tservice_date\tpatient_dfn\n"
    ]
    variants.each do |variant|
      error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(raw_conflict_csv(variant)) }
      refute_match(/QUILLBY/i, error.message, "variant #{variant.inspect}")
      refute_match(/54321/, error.message, "variant #{variant.inspect}")
      refute_match(/caf/i, error.message, "variant #{variant.inspect}")
    end
  end

  test "duplicate required header column ignoring case raises exact duplicate message" do
    header = "document_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount,PAID_AMOUNT\n"
    body = "1000001,12345,ZEPHYR TEST HOSPITAL,99213,2024-06-15,180.00,99.00\n"
    error = assert_raises(ArgumentError) { Corvid::ChsTrdNormalizer.normalize(header + body) }
    assert_equal "duplicate header column: paid_amount", error.message
  end

  test "identical repeated header with leading form feed still skipped and data row uses first header column map" do
    l1 = RAW_CONFLICT_FIXTURE_L1
    l2 = RAW_CONFLICT_FIXTURE_L2
    l3 = "\fdocument_number,patient_dfn,vendor_name,procedure_code,service_date,paid_amount\n"
    l4 = "1000002,54321,QUILLBY SYNTHETIC CLINIC,99214,2024-06-16,250.00\n"
    csv = l1 + l2 + l3 + l4
    result = Corvid::ChsTrdNormalizer.normalize(csv)
    assert_equal 2, result[:rows].size
    assert_empty result[:rejects]
    header_skip = result[:skipped].find { |s| s[:kind] == :header }
    assert_equal({ line: 3, kind: :header }, header_skip)
    assert_equal "1000002", result[:rows][1][:document_number]
    assert_equal "54321", result[:rows][1][:patient_dfn]
    assert_equal 25_000, result[:rows][1][:paid_amount_cents]
  end
end
