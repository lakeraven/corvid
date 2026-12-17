# frozen_string_literal: true

require "test_helper"
require "digest"
require "tmpdir"
require "minitest/mock"

# Loader for OPPS Addendum Q tribal drug add-ons (#341). Loads only from a
# published file whose SHA-256 matches the expected checksum, and replaces
# a whole calendar year in one transaction. All data synthetic.
class Corvid::OppsTribalDrugAddonLoaderTest < ActiveSupport::TestCase
  URL = "https://example.test/addendum_q_cy2026.csv"
  OLD_SHA = ("b2" * 32).freeze

  CSV_V1 = <<~CSV
    calendar_year,hcpcs_code,facility_class,addon_payment
    2026,J9999,ihs,111.11
    2026,J9999,tribal,222.22
    2026,Q9999,ihs,2222.22
  CSV

  # CSV_V1 with every row stamped for +year+.
  def csv_v1_for(year)
    CSV_V1.gsub(/^2026,/, "#{year},")
  end

  setup do
    @dir = Dir.mktmpdir
  end

  teardown do
    FileUtils.remove_entry(@dir) if @dir
  end

  def write(content, name = "q.csv")
    path = File.join(@dir, name)
    File.binwrite(path, content)
    path
  end

  def sha(content)
    Digest::SHA256.hexdigest(content)
  end

  def load!(path:, expected_sha256:, calendar_year: 2026, source_url: URL, release_label: "synthetic_cy2026_q")
    Corvid::OppsTribalDrugAddonLoader.load!(path: path, calendar_year: calendar_year, source_url: source_url,
                 expected_sha256: expected_sha256, release_label: release_label)
  end

  def seed_existing(year: 2026, hcpcs: "J0001", amount: "99.99")
    Corvid::OppsTribalDrugAddon.create!(calendar_year: year, hcpcs_code: hcpcs, facility_class: "ihs",
                  addon_payment: BigDecimal(amount), release_label: "old",
                  source_url: "https://example.test/old.csv", source_checksum_sha256: OLD_SHA)
  end

  def snapshot
    Corvid::OppsTribalDrugAddon.order(:calendar_year, :hcpcs_code, :facility_class)
         .pluck(:calendar_year, :hcpcs_code, :facility_class, :addon_payment, :source_checksum_sha256)
  end

  test "loads rows stamped with release label, source url and computed checksum" do
    path = write(CSV_V1)
    load!(path: path, expected_sha256: sha(CSV_V1))

    rows = Corvid::OppsTribalDrugAddon.where(calendar_year: 2026).order(:hcpcs_code, :facility_class)
    assert_equal 3, rows.size
    row = rows.find_by(hcpcs_code: "J9999", facility_class: "tribal")
    assert_equal BigDecimal("222.22"), row.addon_payment
    rows.each do |r|
      assert_equal "synthetic_cy2026_q", r.release_label
      assert_equal URL, r.source_url
      assert_equal sha(CSV_V1), r.source_checksum_sha256
    end
  end

  test "returns a result with row_count, calendar_year and checksum" do
    path = write(CSV_V1)
    result = load!(path: path, expected_sha256: sha(CSV_V1))
    assert_equal 3, result.row_count
    assert_equal 2026, result.calendar_year
    assert_equal sha(CSV_V1), result.source_checksum_sha256
  end

  test "expected checksum compares case-insensitively after strip" do
    path = write(CSV_V1)
    load!(path: path, expected_sha256: "  #{sha(CSV_V1).upcase}\n")
    assert_equal 3, Corvid::OppsTribalDrugAddon.where(calendar_year: 2026).count
    assert_equal [ sha(CSV_V1) ], Corvid::OppsTribalDrugAddon.distinct.pluck(:source_checksum_sha256)
  end

  test "checksum mismatch raises and leaves existing rows untouched" do
    seed_existing
    before = snapshot
    path = write(CSV_V1)
    assert_raises(Corvid::OppsTribalDrugAddonLoader::ChecksumMismatch) do
      load!(path: path, expected_sha256: sha(CSV_V1 + "tampered"))
    end
    assert_equal before, snapshot
  end

  test "checksum is of the file bytes, so a one-byte change is refused" do
    path = write(CSV_V1.sub("111.11", "111.12"))
    assert_raises(Corvid::OppsTribalDrugAddonLoader::ChecksumMismatch) do
      load!(path: path, expected_sha256: sha(CSV_V1))
    end
    assert_equal 0, Corvid::OppsTribalDrugAddon.count
  end

  test "replaces the whole calendar year and drops hcpcs absent from a corrected file" do
    path1 = write(CSV_V1, "v1.csv")
    load!(path: path1, expected_sha256: sha(CSV_V1))

    v2 = <<~CSV
      calendar_year,hcpcs_code,facility_class,addon_payment
      2026,J9999,ihs,333.33
    CSV
    path2 = write(v2, "v2.csv")
    result = load!(path: path2, expected_sha256: sha(v2), release_label: "synthetic_cy2026_q_correction")

    assert_equal 1, result.row_count
    rows = Corvid::OppsTribalDrugAddon.where(calendar_year: 2026)
    assert_equal 1, rows.count
    row = rows.first
    assert_equal [ "J9999", "ihs", BigDecimal("333.33") ], [ row.hcpcs_code, row.facility_class, row.addon_payment ]
    assert_equal "synthetic_cy2026_q_correction", row.release_label
    assert_equal sha(v2), row.source_checksum_sha256
    refute Corvid::OppsTribalDrugAddon.exists?(calendar_year: 2026, hcpcs_code: "Q9999")
  end

  test "rows for other calendar years are untouched" do
    other = seed_existing(year: 2025, hcpcs: "J9999", amount: "44.44")
    path = write(CSV_V1)
    load!(path: path, expected_sha256: sha(CSV_V1))
    other.reload
    assert_equal BigDecimal("44.44"), other.addon_payment
    assert_equal OLD_SHA, other.source_checksum_sha256
    assert_equal 1, Corvid::OppsTribalDrugAddon.where(calendar_year: 2025).count
  end

  test "parse error propagates and changes nothing" do
    seed_existing
    before = snapshot
    bad = "calendar_year,hcpcs_code,facility_class,addon_payment\n2026,J9999,ihs,abc\n"
    path = write(bad)
    assert_raises(Corvid::CmsOppsAddendumQParser::MalformedFileError) do
      load!(path: path, expected_sha256: sha(bad))
    end
    assert_equal before, snapshot
  end

  test "rejects blank or non-https source_url and changes nothing" do
    seed_existing
    before = snapshot
    path = write(CSV_V1)
    [ nil, "", "  ", "http://example.test/q.csv", "ftp://example.test/q.csv" ].each do |url|
      assert_raises(ArgumentError, "expected ArgumentError for #{url.inspect}") do
        load!(path: path, expected_sha256: sha(CSV_V1), source_url: url)
      end
    end
    assert_equal before, snapshot
  end

  test "rejects expected_sha256 that is not 64 hex chars and changes nothing" do
    seed_existing
    before = snapshot
    path = write(CSV_V1)
    [ nil, "", "abc", "z" * 64, sha(CSV_V1) + "0" ].each do |bad|
      assert_raises(ArgumentError, "expected ArgumentError for #{bad.inspect}") do
        load!(path: path, expected_sha256: bad)
      end
    end
    assert_equal before, snapshot
  end

  test "rejects blank release_label and changes nothing" do
    seed_existing
    before = snapshot
    path = write(CSV_V1)
    [ nil, "", "   " ].each do |label|
      assert_raises(ArgumentError, "expected ArgumentError for #{label.inspect}") do
        load!(path: path, expected_sha256: sha(CSV_V1), release_label: label)
      end
    end
    assert_equal before, snapshot
  end

  test "rejects calendar_year that is not an Integer between 2000 and 2100" do
    seed_existing
    before = snapshot
    path = write(CSV_V1)
    [ nil, "2026", 2026.0, 1999, 2101 ].each do |year|
      assert_raises(ArgumentError, "expected ArgumentError for #{year.inspect}") do
        load!(path: path, expected_sha256: sha(CSV_V1), calendar_year: year)
      end
    end
    assert_equal before, snapshot
  end

  test "accepts boundary calendar years 2000 and 2100" do
    [ 2000, 2100 ].each do |year|
      content = csv_v1_for(year)
      load!(path: write(content, "q#{year}.csv"), expected_sha256: sha(content), calendar_year: year)
    end
    assert_equal 3, Corvid::OppsTribalDrugAddon.where(calendar_year: 2000).count
    assert_equal 3, Corvid::OppsTribalDrugAddon.where(calendar_year: 2100).count
  end

  # -- gate round 1 ----------------------------------------------------------

  test "file whose rows say another year raises MalformedFileError and changes nothing" do
    seed_existing
    before = snapshot
    content = csv_v1_for(2025)
    path = write(content)
    assert_raises(Corvid::CmsOppsAddendumQParser::MalformedFileError) do
      load!(path: path, expected_sha256: sha(content), calendar_year: 2026)
    end
    assert_equal before, snapshot
  end

  test "stores source_url stripped of surrounding whitespace" do
    path = write(CSV_V1)
    load!(path: path, expected_sha256: sha(CSV_V1), source_url: "  https://example.test/q.csv  ")
    assert_equal [ "https://example.test/q.csv" ],
                 Corvid::OppsTribalDrugAddon.where(calendar_year: 2026).distinct.pluck(:source_url)
  end

  test "load succeeds inside an outer transaction and replaces the year snapshot" do
    seed_existing
    other = seed_existing(year: 2025, hcpcs: "J9999", amount: "44.44")
    path = write(CSV_V1)
    result = nil
    ActiveRecord::Base.transaction do
      result = load!(path: path, expected_sha256: sha(CSV_V1))
    end
    assert_equal 3, result.row_count
    assert_equal [ [ "J9999", "ihs" ], [ "J9999", "tribal" ], [ "Q9999", "ihs" ] ],
                 Corvid::OppsTribalDrugAddon.where(calendar_year: 2026)
                   .order(:hcpcs_code, :facility_class).pluck(:hcpcs_code, :facility_class)
    refute Corvid::OppsTribalDrugAddon.exists?(calendar_year: 2026, hcpcs_code: "J0001")
    assert_equal BigDecimal("44.44"), other.reload.addon_payment
  end

  # -- gate round 2 ----------------------------------------------------------

  test "stores release_label stripped" do
    path = write(CSV_V1)
    load!(path: path, expected_sha256: sha(CSV_V1), release_label: "  cy2026  ")
    assert_equal [ "cy2026" ], Corvid::OppsTribalDrugAddon.where(calendar_year: 2026).distinct.pluck(:release_label)
  end

  test "rejects a non-String release_label and changes nothing" do
    seed_existing
    before = snapshot
    path = write(CSV_V1)
    [ :cy2026, 2026, [ "cy2026" ] ].each do |label|
      assert_raises(ArgumentError, "expected ArgumentError for #{label.inspect}") do
        load!(path: path, expected_sha256: sha(CSV_V1), release_label: label)
      end
    end
    assert_equal before, snapshot
  end

  test "rejects an https source_url without a host and changes nothing" do
    seed_existing
    before = snapshot
    path = write(CSV_V1)
    [ "https://", "https:///x", "https:// /x", "https://exa mple.test/q.csv" ].each do |url|
      assert_raises(ArgumentError, "expected ArgumentError for #{url.inspect}") do
        load!(path: path, expected_sha256: sha(CSV_V1), source_url: url)
      end
    end
    assert_equal before, snapshot
  end

  # -- gate round 3 ----------------------------------------------------------

  test "failure after delete inside a rescuing outer transaction leaves the year's rows unchanged" do
    seed_existing
    seed_existing(hcpcs: "J0002", amount: "88.88")
    before = snapshot
    path = write(CSV_V1)
    raised = nil
    Corvid::OppsTribalDrugAddon.transaction do
      Corvid::OppsTribalDrugAddon.stub(:insert_all!, ->(*) { raise ArgumentError, "synthetic failure before SQL" }) do
        load!(path: path, expected_sha256: sha(CSV_V1))
      end
    rescue ArgumentError => e
      raised = e
    end
    assert_kind_of ArgumentError, raised
    assert_equal "synthetic failure before SQL", raised.message
    assert_equal before, snapshot
  end

  test "rejects a release_label containing a NUL byte and changes nothing" do
    seed_existing
    before = snapshot
    path = write(CSV_V1)
    assert_raises(ArgumentError) do
      load!(path: path, expected_sha256: sha(CSV_V1), release_label: "synthetic\u0000label")
    end
    assert_equal before, snapshot
  end

  test "NUL byte release_label rejected inside a rescuing outer transaction leaves the year's rows unchanged" do
    seed_existing
    before = snapshot
    path = write(CSV_V1)
    raised = nil
    Corvid::OppsTribalDrugAddon.transaction do
      load!(path: path, expected_sha256: sha(CSV_V1), release_label: "synthetic\u0000label")
    rescue ArgumentError => e
      raised = e
    end
    assert_kind_of ArgumentError, raised
    assert_equal before, snapshot
  end
end
