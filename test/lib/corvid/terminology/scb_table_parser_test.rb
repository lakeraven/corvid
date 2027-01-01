# frozen_string_literal: true

require "test_helper"
require "digest"
require_relative "../../../support/scb_table_fixture_helper"

class Corvid::Terminology::ScbTableParserTest < ActiveSupport::TestCase
  include ScbTableFixtureHelper

  setup do
    @tmpdir = Dir.mktmpdir("scb_parser")
  end

  teardown do
    FileUtils.rm_rf(@tmpdir)
  end

  def parse(path, table:, loaded_at: LOADED_AT)
    Corvid::Terminology::ScbTableParser.parse(path, table: table, loaded_at: loaded_at)
  end

  def write_path(name, rows)
    path = File.join(@tmpdir, name)
    write_scb_crlf(path, rows)
    path
  end

  test "valid tribe table builds CodeSystem with retired inactive row" do
    path = write_path("tribe_valid.csv", TRIBE_VALID_ROWS)
    payload = File.binread(path)
    result = parse(path, table: "tribe")

    assert result.ok?, "expected ok, errors=#{result.errors.inspect} rejected=#{result.rejected.inspect}"
    assert_equal 4, result.source_rows
    assert_equal 4, result.loaded

    cs = result.code_system
    assert cs.is_a?(Hash)
    assert_equal "CodeSystem", cs["resourceType"]
    assert_equal "https://lakeraven.com/fhir/CodeSystem/ihs-scb-tribe", cs["url"]
    assert_equal sha256_hex(payload), cs["version"]
    assert_equal "active", cs["status"]
    assert_equal "complete", cs["content"]
    assert_equal LOADED_AT.utc.iso8601, cs["date"]
    assert_equal "Indian Health Service", cs["publisher"]
    assert cs["name"].is_a?(String) || cs["title"].is_a?(String)
    assert_includes cs["description"].to_s, "tribe"
    assert_includes cs["description"].to_s, cs["version"]
    assert_equal 4, cs["count"]
    assert_equal true, cs["caseSensitive"]
    assert_equal(
      [ { "code" => "status", "uri" => "http://hl7.org/fhir/concept-properties#status", "type" => "code" } ],
      cs["property"]
    )

    concepts = cs["concept"]
    assert_equal 4, concepts.size
    assert_equal "901", concepts[0]["code"]
    assert_equal "Synthetic Tribe Alpha", concepts[0]["display"]
    assert_equal "active", concepts[0]["property"].first["valueCode"]

    retired = concepts.find { |c| c["code"] == "904" }
    assert_equal "retired", retired["property"].first["valueCode"]

    model = Corvid::Terminology::CodeSystem.from_fhir(cs)
    assert_equal true, model.concept("901").active
    assert_equal true, model.concept("902").active
    assert_equal true, model.concept("903").active
    assert_equal false, model.concept("904").active
  end

  test "version is stable SHA-256 only" do
    path = write_path("tribe_stable.csv", TRIBE_VALID_ROWS)
    first = parse(path, table: "tribe")
    second = parse(path, table: "tribe", loaded_at: Time.utc(2002, 1, 1))
    assert_equal first.code_system["version"], second.code_system["version"]
  end

  test "facility table uses ASUFAC Code column" do
    rows = [
      "ASUFAC Code,Facility,Status,Extra",
      "F001,Synthetic Facility One,Active,note"
    ]
    path = write_path("facility.csv", rows)
    result = parse(path, table: "facility")
    assert result.ok?
    assert_equal "F001", result.code_system["concept"].first["code"]
  end

  test "columns may appear in any order" do
    rows = [
      "Active Flag,Code,Tribe",
      "Active,901,Synthetic Tribe Alpha"
    ]
    path = write_path("reordered.csv", rows)
    result = parse(path, table: "tribe")
    assert result.ok?
    assert_equal "901", result.code_system["concept"].first["code"]
  end

  test "tribe table requires Active Flag not Status column" do
    rows = [
      "Code,Tribe,Status",
      "901,Synthetic Tribe Alpha,Active"
    ]
    path = write_path("tribe_status_col.csv", rows)
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_includes result.errors, :missing_column
    assert_nil result.code_system
  end

  test "unsupported table slug is refused" do
    path = write_path("tribe.csv", TRIBE_VALID_ROWS)
    result = parse(path, table: "not-a-scb-table")
    refute result.ok?
    assert_includes result.errors, :unsupported_table
    assert_equal 0, result.loaded
  end

  test "html page is refused" do
    path = File.join(@tmpdir, "page.html")
    File.binwrite(path, "<html><body>export</body></html>\r\n")
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_includes result.errors, :html_page
    assert_nil result.source_rows
  end

  test "file unreadable for missing path directory and URL string" do
    %w[
      /tmp/scb_missing_#{Process.pid}_noop.csv
      https://example.invalid/scb.csv
    ].each do |bad_path|
      result = parse(bad_path, table: "tribe")
      refute result.ok?
      assert_includes result.errors, :file_unreadable
      assert_nil result.source_rows
    end

    dir = File.join(@tmpdir, "adir")
    Dir.mkdir(dir)
    result = parse(dir, table: "tribe")
    refute result.ok?
    assert_includes result.errors, :file_unreadable
  end

  test "header only is no_rows" do
    path = write_path("header_only.csv", [ TRIBE_HEADER ])
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_includes result.errors, :no_rows
    assert_equal 0, result.source_rows
  end

  test "missing required column" do
    path = write_path("no_code.csv", [ "Tribe,Active Flag", "Synthetic Tribe Alpha,Active" ])
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_includes result.errors, :missing_column
  end

  test "duplicate required header name is missing_column" do
    path = write_path("dup_header.csv", [ "Code,Code,Tribe,Active Flag" ])
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_includes result.errors, :missing_column
  end

  test "file must end with CRLF terminator" do
    path = File.join(@tmpdir, "no_crlf_end.csv")
    File.binwrite(path, TRIBE_VALID_ROWS.join("\r\n"))
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_includes result.errors, :missing_crlf_terminator
  end

  test "LF-only line endings inside file are control_character" do
    path = File.join(@tmpdir, "lf_inside.csv")
    File.binwrite(path, "#{TRIBE_HEADER}\r\n901,Synthetic Tribe\nAlpha,Active\r\n")
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 2, :control_character ] ], result.rejected
  end

  test "bare CR inside description is control_character" do
    path = File.join(@tmpdir, "cr_inside.csv")
    File.binwrite(path, "#{TRIBE_HEADER}\r\n901,Synthetic Tribe\rAlpha,Active\r\n")
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 2, :control_character ] ], result.rejected
  end

  test "invalid UTF-8 in file is refused as invalid_encoding" do
    path = File.join(@tmpdir, "invalid_utf8.csv")
    File.binwrite(path, "#{TRIBE_HEADER}\r\n901,Synthetic Tribe\xFF,Active\r\n")
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_includes result.errors, :invalid_encoding
    assert_nil result.code_system
  end

  test "UTF-8 BOM is ignored" do
    path = File.join(@tmpdir, "bom.csv")
    payload = "\xEF\xBB\xBF#{tribe_valid_payload}"
    File.binwrite(path, payload)
    result = parse(path, table: "tribe")
    assert result.ok?
    assert_equal sha256_hex(payload), result.code_system["version"]
  end

  test "blank line in middle is field_count on that line" do
    rows = TRIBE_VALID_ROWS.dup
    rows.insert(2, "")
    path = write_path("blank_line.csv", rows)
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 3, :field_count ] ], result.rejected
  end

  test "row with too few fields is field_count" do
    rows = TRIBE_VALID_ROWS + [ "905,Synthetic Tribe Epsilon" ]
    path = write_path("short_row.csv", rows)
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 6, :field_count ] ], result.rejected
  end

  test "duplicate code is rejected with line number" do
    rows = TRIBE_VALID_ROWS + [ "901,Synthetic Tribe Duplicate,Active" ]
    path = write_path("dup_code.csv", rows)
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 6, :duplicate_code ] ], result.rejected
  end

  test "tab in code is control_character" do
    path = File.join(@tmpdir, "tab_code.csv")
    File.binwrite(path, "#{TRIBE_HEADER}\r\n90\t1,Synthetic Tribe Tab,Active\r\n")
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 2, :control_character ] ], result.rejected
  end

  test "NUL in code is control_character" do
    path = File.join(@tmpdir, "nul_code.csv")
    File.binwrite(path, "#{TRIBE_HEADER}\r\n90\x001,Synthetic Tribe Nul,Active\r\n")
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 2, :control_character ] ], result.rejected
  end

  test "non-breaking space in code is invalid_code" do
    nbsp = "\u00A0"
    cases = [
      [ "#{nbsp}901", "leading nbsp" ],
      [ "901#{nbsp}", "trailing nbsp" ],
      [ "90#{nbsp}1", "inner nbsp" ]
    ]
    cases.each_with_index do |(code, label), idx|
      path = File.join(@tmpdir, "nbsp_#{idx}.csv")
      File.binwrite(path, "#{TRIBE_HEADER}\r\n#{code},Synthetic Tribe #{label},Active\r\n")
      result = parse(path, table: "tribe")
      refute result.ok?, label
      assert_equal [ [ 2, :invalid_code ] ], result.rejected
    end
  end

  test "other Unicode whitespace in code is invalid_code" do
    path = File.join(@tmpdir, "em_space_code.csv")
    File.binwrite(path, "#{TRIBE_HEADER}\r\n90\u20031,Synthetic Tribe Em Space,Active\r\n")
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 2, :invalid_code ] ], result.rejected
  end

  test "form feed in data row is control_character" do
    path = File.join(@tmpdir, "form_feed.csv")
    File.binwrite(path, "#{TRIBE_HEADER}\r\n901,Synthetic\u000CTribe,Active\r\n")
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 2, :control_character ] ], result.rejected
  end

  test "U+2028 or U+2029 in data row is control_character" do
    [ "\u2028", "\u2029" ].each_with_index do |sep, idx|
      path = File.join(@tmpdir, "line_sep_#{idx}.csv")
      File.binwrite(path, "#{TRIBE_HEADER}\r\n901,Synthetic#{sep}Tribe,Active\r\n")
      result = parse(path, table: "tribe")
      refute result.ok?
      assert_equal [ [ 2, :control_character ] ], result.rejected
    end
  end

  test "invalid code cases" do
    cases = [
      [ "", :invalid_code ],
      [ " 901", :invalid_code ],
      [ "901 ", :invalid_code ],
      [ "90  1", :invalid_code ]
    ]
    cases.each_with_index do |(code, reason), idx|
      rows = [ TRIBE_HEADER, "#{code},Synthetic Tribe Row#{idx},Active" ]
      path = write_path("invalid_code_#{idx}.csv", rows)
      result = parse(path, table: "tribe")
      refute result.ok?, "expected refusal for code #{code.inspect}"
      assert_equal [ [ 2, reason ] ], result.rejected
    end
  end

  test "leading zeros preserved in code" do
    rows = [ TRIBE_HEADER, "0901,Synthetic Tribe Leading Zero,Active" ]
    path = write_path("leading_zero.csv", rows)
    result = parse(path, table: "tribe")
    assert result.ok?
    assert_equal "0901", result.code_system["concept"].first["code"]
  end

  test "blank description after strip is rejected" do
    rows = [ TRIBE_HEADER, "901,   ,Active" ]
    path = write_path("blank_desc.csv", rows)
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 2, :blank_description ] ], result.rejected
  end

  test "unknown status including blank is rejected" do
    [ "Pending", "" ].each_with_index do |status, idx|
      rows = [ TRIBE_HEADER, "90#{idx},Synthetic Tribe Status#{idx},#{status}" ]
      path = write_path("bad_status_#{idx}.csv", rows)
      result = parse(path, table: "tribe")
      refute result.ok?
      assert_equal [ [ 2, :unknown_status ] ], result.rejected
    end
  end

  test "status values are case insensitive" do
    rows = [
      TRIBE_HEADER,
      "901,Synthetic Tribe Alpha,active",
      "902,Synthetic Tribe Beta,INACTIVE"
    ]
    path = write_path("case_status.csv", rows)
    result = parse(path, table: "tribe")
    assert result.ok?
    concepts = result.code_system["concept"]
    assert_equal "active", concepts[0]["property"].first["valueCode"]
    assert_equal "retired", concepts[1]["property"].first["valueCode"]
  end

  test "any rejected row makes ok false and loaded zero" do
    rows = TRIBE_VALID_ROWS + [ "905,,Active" ]
    path = write_path("one_bad.csv", rows)
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal 0, result.loaded
    assert_nil result.code_system
  end

  # Round-2 review (#437) — expected to fail until invisible-char and header checks land.

  test "round2 P1 description of only invisible characters is blank_description" do
    [ "\u00A0", "\u200B" ].each_with_index do |invisible, idx|
      path = File.join(@tmpdir, "invisible_desc_#{idx}.csv")
      File.binwrite(path, "#{TRIBE_HEADER}\r\n901,#{invisible},Active\r\n")
      result = parse(path, table: "tribe")
      refute result.ok?, "expected refusal for invisible description #{idx}"
      assert_equal [ [ 2, :blank_description ] ], result.rejected
    end
  end

  test "round2 P2 Unicode format characters and non-NFC code are invalid_code" do
    format_cases = [
      [ "90\uFEFF1", "bom inside code" ],
      [ "90\u200B1", "zero width space" ],
      [ "90\u00AD1", "soft hyphen" ],
      [ "90\u202E1", "rtl override" ]
    ]
    format_cases.each_with_index do |(code, label), idx|
      path = File.join(@tmpdir, "format_code_#{idx}.csv")
      File.binwrite(path, "#{TRIBE_HEADER}\r\n#{code},Synthetic Tribe #{label},Active\r\n")
      result = parse(path, table: "tribe")
      refute result.ok?, label
      assert_equal [ [ 2, :invalid_code ] ], result.rejected
    end

    nfd_code = "cafe\u0301"
    path = File.join(@tmpdir, "nfd_code.csv")
    File.binwrite(path, "#{TRIBE_HEADER}\r\n#{nfd_code},Synthetic Tribe NFD,Active\r\n")
    result = parse(path, table: "tribe")
    refute result.ok?
    assert_equal [ [ 2, :invalid_code ] ], result.rejected
  end

  test "round2 P3 header row control character or bare LF in extra column is rejected on line 1" do
    [
      [ "Syn\u0007thetic", "bell in header column" ],
      [ "Col\u000AName", "bare LF in header column" ]
    ].each_with_index do |(extra_header, label), idx|
      path = File.join(@tmpdir, "header_control_#{idx}.csv")
      File.binwrite(
        path,
        "Code,Tribe,Active Flag,#{extra_header}\r\n901,Synthetic Tribe Alpha,Active,note\r\n"
      )
      result = parse(path, table: "tribe")
      refute result.ok?, label
      assert_equal [ [ 1, :control_character ] ], result.rejected
    end
  end
end
