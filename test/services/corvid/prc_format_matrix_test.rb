# frozen_string_literal: true

require "test_helper"

# Pins the parsed + imported outcome of every PRC export format fixture so CI
# enforces FORMAT_MATRIX.md (issue #354).
#
# Every expected value below was computed by reading the fixture by hand, not
# by running the importer and copying its output. Money is integer cents; the
# importer truncates sub-cent values toward zero (185.0099 -> 18500).
#
# Keys are fixture filenames. A bare name lives in the formats/ directory; a
# name with a slash is a path relative to the engine root. The coverage guard
# requires the bare-name keys to match formats/*.prc on disk exactly.
class Corvid::PrcFormatMatrixTest < ActiveSupport::TestCase
  FORMATS_DIR = Corvid::Engine.root.join("test/fixtures/overpayment_recovery/formats")

  CLEAN = { duplicate_obligation_ids: [], duplicate_payment_ids: [], rows_missing_date: 0 }.freeze

  EXPECTATIONS = {
    "standard_v1.prc" => {
      outcome: :accepted,
      facility: "SEA",
      result: {
        obligations_imported: 2, obligations_inserted: 2, obligations_updated: 0,
        payments_parsed: 3, payments_imported: 3, payments_dropped_orphan: 0,
        trailer_check: :ok, sub_cent_truncations: 0
      },
      new_keys: CLEAN,
      obligation_count: 2, payment_count: 3,
      obligation_paid_cents_sum: 4_218_500, payment_cents_sum: 4_218_500
    },
    "extended_fields_v1.prc" => {
      outcome: :accepted,
      facility: "SEA",
      result: {
        obligations_imported: 2, obligations_inserted: 2, obligations_updated: 0,
        payments_parsed: 2, payments_imported: 2, payments_dropped_orphan: 0,
        trailer_check: :ok, sub_cent_truncations: 0
      },
      new_keys: CLEAN,
      obligation_count: 2, payment_count: 2,
      obligation_paid_cents_sum: 4_518_000, payment_cents_sum: 4_518_000
    },
    "payment_before_obligation_v1.prc" => {
      outcome: :accepted,
      facility: "SEA",
      result: {
        obligations_imported: 1, obligations_inserted: 1, obligations_updated: 0,
        payments_parsed: 2, payments_imported: 2, payments_dropped_orphan: 0,
        trailer_check: :ok, sub_cent_truncations: 0
      },
      new_keys: CLEAN,
      obligation_count: 1, payment_count: 2,
      obligation_paid_cents_sum: 50_000, payment_cents_sum: 100_000,
      payments: {
        "PMT-FMT-3001" => { obligation_id: "OBL-FMT-3001", amount_cents: 50_000 },
        "PMT-FMT-3002" => { obligation_id: "OBL-FMT-3001", amount_cents: 50_000 }
      }
    },
    "no_trailer_v1.prc" => {
      outcome: :accepted,
      facility: "SEA",
      result: {
        obligations_imported: 2, obligations_inserted: 2, obligations_updated: 0,
        payments_parsed: 2, payments_imported: 2, payments_dropped_orphan: 0,
        trailer_check: :missing, sub_cent_truncations: 0
      },
      new_keys: CLEAN,
      obligation_count: 2, payment_count: 2,
      obligation_paid_cents_sum: 43_500, payment_cents_sum: 43_500
    },
    "invalid_dates_v1.prc" => {
      outcome: :accepted,
      facility: "SEA",
      result: {
        obligations_imported: 2, obligations_inserted: 2, obligations_updated: 0,
        payments_parsed: 2, payments_imported: 2, payments_dropped_orphan: 0,
        trailer_check: :ok, sub_cent_truncations: 0
      },
      # O 20250230 (no Feb 30), O BADDATE, P 20251401 (month 14) parse to nil.
      new_keys: { duplicate_obligation_ids: [], duplicate_payment_ids: [], rows_missing_date: 3 },
      obligation_count: 2, payment_count: 2,
      obligation_paid_cents_sum: 4_218_500, payment_cents_sum: 4_218_500,
      obligations: {
        "OBL-FMT-5001" => { service_date: nil, paid_amount_cents: 18_500 },
        "OBL-FMT-5002" => { service_date: nil, paid_amount_cents: 4_200_000 }
      },
      payments: {
        "PMT-FMT-5001" => { paid_date: nil, amount_cents: 18_500 },
        "PMT-FMT-5002" => { paid_date: Date.new(2025, 5, 21), amount_cents: 4_200_000 }
      },
      reanalysis: { analyses: 2, recovery_confidence: "missing_service_date" }
    },
    "alternate_header_type_v2.prc" => {
      outcome: :accepted,
      facility: "YAK",
      result: {
        obligations_imported: 2, obligations_inserted: 2, obligations_updated: 0,
        payments_parsed: 2, payments_imported: 2, payments_dropped_orphan: 0,
        trailer_check: :ok, sub_cent_truncations: 0
      },
      new_keys: CLEAN,
      obligation_count: 2, payment_count: 2,
      obligation_paid_cents_sum: 1_520_000, payment_cents_sum: 1_520_000
    },
    "malformed_no_header.prc" => {
      outcome: :rejected,
      error: Corvid::PrcImporter::MalformedExportError,
      message: "missing header"
    },
    "duplicate_ids_v1.prc" => {
      outcome: :accepted,
      facility: "SEA",
      # Last record wins; trailer states 2 O / 2 P / 385.00, which matches the
      # raw parsed rows (185.00 + 200.00), so the trailer is :ok.
      result: {
        obligations_imported: 2, obligations_inserted: 1, obligations_updated: 0,
        payments_parsed: 2, payments_imported: 1, payments_dropped_orphan: 0,
        trailer_check: :ok, sub_cent_truncations: 0
      },
      new_keys: {
        duplicate_obligation_ids: [ "OBL-FMT-8001" ],
        duplicate_payment_ids: [ "PMT-FMT-8001" ],
        rows_missing_date: 0
      },
      obligation_count: 1, payment_count: 1,
      obligation_paid_cents_sum: 20_000, payment_cents_sum: 20_000,
      obligations: {
        "OBL-FMT-8001" => { paid_amount_cents: 20_000, billed_amount_cents: 20_000 }
      },
      payments: {
        "PMT-FMT-8001" => { amount_cents: 20_000, paid_date: Date.new(2025, 5, 19), obligation_id: "OBL-FMT-8001" }
      }
    },
    "amount_precision_extremes_v1.prc" => {
      outcome: :accepted,
      facility: "SEA",
      # Sub-cent fields: O-9001 billed + paid (185.0099; savings/balance are
      # 0.0000) and P-9001 amount = 3. Parsed payment total is
      # 1000000185.0099 vs stated 1000000185.01, so the trailer mismatches.
      result: {
        obligations_imported: 3, obligations_inserted: 3, obligations_updated: 0,
        payments_parsed: 3, payments_imported: 3, payments_dropped_orphan: 0,
        trailer_check: :mismatched, sub_cent_truncations: 3
      },
      new_keys: CLEAN,
      obligation_count: 3, payment_count: 3,
      obligation_paid_cents_sum: 100_000_018_500, payment_cents_sum: 100_000_018_500,
      obligations: {
        "OBL-FMT-9001" => { paid_amount_cents: 18_500, billed_amount_cents: 18_500, savings_cents: 0, balance_cents: 0 },
        "OBL-FMT-9002" => { paid_amount_cents: 99_999_999_999, billed_amount_cents: 99_999_999_999 },
        "OBL-FMT-9003" => { paid_amount_cents: 1, billed_amount_cents: 1 }
      },
      payments: {
        "PMT-FMT-9001" => { amount_cents: 18_500 },
        "PMT-FMT-9002" => { amount_cents: 99_999_999_999 },
        "PMT-FMT-9003" => { amount_cents: 1 }
      }
    },
    "unknown_record_types_v1.prc" => {
      outcome: :accepted,
      facility: "SEA",
      result: {
        obligations_imported: 1, obligations_inserted: 1, obligations_updated: 0,
        payments_parsed: 1, payments_imported: 1, payments_dropped_orphan: 0,
        trailer_check: :ok, sub_cent_truncations: 0
      },
      new_keys: CLEAN,
      obligation_count: 1, payment_count: 1,
      obligation_paid_cents_sum: 18_500, payment_cents_sum: 18_500
    },
    "unmapped_facility_v1.prc" => {
      outcome: :accepted,
      facility: "XYZ",
      result: {
        obligations_imported: 2, obligations_inserted: 2, obligations_updated: 0,
        payments_parsed: 2, payments_imported: 2, payments_dropped_orphan: 0,
        trailer_check: :ok, sub_cent_truncations: 0
      },
      new_keys: CLEAN,
      obligation_count: 2, payment_count: 2,
      obligation_paid_cents_sum: 4_218_500, payment_cents_sum: 4_218_500,
      reanalysis: { analyses: 2, recovery_confidence: "unmapped_facility" }
    },
    "test/fixtures/overpayment_recovery/rpms_prc_export_high_coverage.prc" => {
      outcome: :accepted,
      facility: "SEA",
      # 13 P rows, one (PMT-HC-ORPHAN, 999.00) references an obligation not in
      # the file. Trailer total 103919.88 includes the orphan and matches.
      result: {
        obligations_imported: 11, obligations_inserted: 11, obligations_updated: 0,
        payments_parsed: 13, payments_imported: 12, payments_dropped_orphan: 1,
        trailer_check: :ok, sub_cent_truncations: 0
      },
      new_keys: CLEAN,
      obligation_count: 11, payment_count: 12,
      obligation_paid_cents_sum: 10_292_088, payment_cents_sum: 10_292_088
    }
  }.freeze

  def self.fixture_path(key)
    key.include?("/") ? Corvid::Engine.root.join(key) : FORMATS_DIR.join(key)
  end

  def self.tenant_for(key)
    "tnt_fmt_#{File.basename(key, '.prc')}"
  end

  test "every formats/*.prc fixture has exactly one expectation and no key is stale" do
    on_disk = Dir.glob(FORMATS_DIR.join("*.prc").to_s).map { |p| File.basename(p) }.sort
    keyed = EXPECTATIONS.keys.reject { |k| k.include?("/") }.sort

    assert_equal on_disk, keyed,
                 "formats/*.prc on disk and EXPECTATIONS keys must match exactly"
    EXPECTATIONS.keys.select { |k| k.include?("/") }.each do |k|
      assert File.exist?(fixture_path(k)), "expectation key #{k} has no file on disk"
    end
  end

  EXPECTATIONS.each do |key, expected|
    test "format matrix: #{key}" do
      path = self.class.fixture_path(key)
      tenant = self.class.tenant_for(key)
      source_file = File.basename(key)
      contents = File.read(path)

      if expected[:outcome] == :rejected
        assert_rejected(contents, tenant, source_file, expected)
      else
        assert_accepted(contents, tenant, source_file, expected)
      end
    end
  end

  test "importer: lenient-looking dates import as nil and count as missing" do
    export = <<~PRC
      H^PRC_EXPORT^SEA^20260511^1
      O^OBL-FMT-STRICT1^DFN280001^VEND18001^OFFICE_VISIT_EST^20250515JUNK^A^185.00^185.00^0.00^0.00^2025
      P^OBL-FMT-STRICT1^PMT-FMT-STRICT1^XXXX0515^CHKSTRICT1^185.00^STRICT_DATE_CLINIC
      T^1^1^1^185.00^0.00
    PRC

    with_tenant("tnt_fmt_strict_dates") do
      result = Corvid::PrcImporter.import(export, source_file: "strict_dates_inline.prc")

      assert_equal 1, Corvid::PrcObligation.count
      assert_equal 1, Corvid::PrcPayment.count
      assert_nil Corvid::PrcObligation.find_by!(obligation_id: "OBL-FMT-STRICT1").service_date,
                 "service_date 20250515JUNK must import as nil"
      assert_nil Corvid::PrcPayment.find_by!(payment_id: "PMT-FMT-STRICT1").paid_date,
                 "paid_date XXXX0515 must import as nil"
      assert_equal 2, result[:rows_missing_date]
    end
  end

  # Issue #354 gate: duplicate / missing-date log lines carry counts and the
  # source file only, never an id or DFN value. Assertions are wording-agnostic.
  test "duplicate-id warning logs counts and source file, never id or DFN values" do
    source_file = "duplicate_ids_v1.prc"
    contents = File.read(FORMATS_DIR.join(source_file))
    result = nil

    log = capture_warns do
      with_tenant(self.class.tenant_for(source_file)) do
        result = Corvid::PrcImporter.import(contents, source_file: source_file)
      end
    end

    dup_lines = log.lines.grep(/duplicate/i)
    refute_empty dup_lines, "expected a duplicate warning in:\n#{log}"
    dup_text = dup_lines.join
    assert_includes dup_text, source_file
    counts = standalone_integers(dup_text.gsub(source_file, ""))
    assert_operator counts.count(1), :>=, 2,
                    "expected the counts 1 obligation id and 1 payment id in: #{dup_text}"
    [ "OBL-FMT-8001", "PMT-FMT-8001", "DFN270001", "DFN" ].each do |value|
      refute_includes log, value, "warning log must not carry #{value}"
    end

    # The result hash keeps returning the id arrays.
    assert_equal [ "OBL-FMT-8001" ], result[:duplicate_obligation_ids]
    assert_equal [ "PMT-FMT-8001" ], result[:duplicate_payment_ids]
  end

  test "missing-date warning logs the count and source file, never a DFN" do
    source_file = "invalid_dates_v1.prc"
    contents = File.read(FORMATS_DIR.join(source_file))

    log = capture_warns do
      with_tenant(self.class.tenant_for(source_file)) do
        Corvid::PrcImporter.import(contents, source_file: source_file)
      end
    end

    date_lines = log.lines.grep(/date/i).select { |line| line.include?(source_file) }
    refute_empty date_lines, "expected a missing-date warning naming #{source_file} in:\n#{log}"
    assert date_lines.any? { |line| standalone_integers(line.gsub(source_file, "")).include?(3) },
           "expected the count 3 in a missing-date warning: #{date_lines.join}"
    refute_includes log, "DFN", "warning log must not carry a DFN"
  end

  private

  # Capture Rails.logger.warn output for the duration of the block (same
  # technique as prc_importer_test.rb).
  def capture_warns
    captured = StringIO.new
    original_logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(captured)
    Rails.logger.level = ::Logger::WARN
    yield
    captured.string
  ensure
    Rails.logger = original_logger if original_logger
  end

  def standalone_integers(text)
    text.scan(/(?<![\w.-])\d+(?![\w.-])/).map(&:to_i)
  end

  def fixture_path(key)
    self.class.fixture_path(key)
  end

  def assert_rejected(contents, tenant, source_file, expected)
    # Tenant-scoped counts can hide a write under another tenant; also
    # measure across all tenants.
    unscoped_obligations_before = Corvid::PrcObligation.unscoped.count
    unscoped_payments_before = Corvid::PrcPayment.unscoped.count

    with_tenant(tenant) do
      error = assert_raises(expected[:error]) do
        Corvid::PrcImporter.import(contents, source_file: source_file)
      end
      assert_includes error.message, expected[:message]

      assert_equal 0, Corvid::PrcObligation.count, "a rejected file must persist no obligations"
      assert_equal 0, Corvid::PrcPayment.count, "a rejected file must persist no payments"
    end

    assert_equal unscoped_obligations_before, Corvid::PrcObligation.unscoped.count,
                 "a rejected file must persist no obligations under any tenant"
    assert_equal unscoped_payments_before, Corvid::PrcPayment.unscoped.count,
                 "a rejected file must persist no payments under any tenant"
  end

  def assert_accepted(contents, tenant, source_file, expected)
    with_tenant(tenant) do
      result = Corvid::PrcImporter.import(contents, source_file: source_file)

      expected[:result].each do |name, value|
        assert_equal value, result[name], "result[#{name.inspect}]"
      end

      assert_equal expected[:obligation_count], Corvid::PrcObligation.count, "persisted obligations"
      assert_equal expected[:payment_count], Corvid::PrcPayment.count, "persisted payments"
      assert_equal expected[:obligation_paid_cents_sum], Corvid::PrcObligation.sum(:paid_amount_cents),
                   "sum of obligation paid_amount_cents"
      assert_equal expected[:payment_cents_sum], Corvid::PrcPayment.sum(:amount_cents),
                   "sum of payment amount_cents"
      assert_equal [ expected[:facility] ], Corvid::PrcObligation.distinct.pluck(:facility_identifier),
                   "every obligation carries the header facility code"

      assert_obligation_fields(expected.fetch(:obligations, {}))
      assert_payment_fields(expected.fetch(:payments, {}))
      assert_reanalysis(tenant, expected[:reanalysis]) if expected[:reanalysis]

      # New result keys (issue #354) last, so a failure here does not mask the
      # assertions above.
      expected[:new_keys].each do |name, value|
        assert result.key?(name), "result is missing the #{name.inspect} key"
        assert_equal value, result[name], "result[#{name.inspect}]"
      end
    end
  end

  def assert_obligation_fields(expected_rows)
    expected_rows.each do |obligation_id, fields|
      row = Corvid::PrcObligation.find_by!(obligation_id: obligation_id)
      fields.each do |field, value|
        assert_field value, row.public_send(field), "#{obligation_id}.#{field}"
      end
    end
  end

  def assert_payment_fields(expected_rows)
    expected_rows.each do |payment_id, fields|
      row = Corvid::PrcPayment.find_by!(payment_id: payment_id)
      fields.each do |field, value|
        actual = field == :obligation_id ? row.prc_obligation.obligation_id : row.public_send(field)
        assert_field value, actual, "#{payment_id}.#{field}"
      end
    end
  end

  def assert_field(expected, actual, label)
    if expected.nil?
      assert_nil actual, label
    else
      assert_equal expected, actual, label
    end
  end

  def assert_reanalysis(tenant, expected)
    Corvid::PrcImporter.reanalyze(tenant: tenant)

    analyses = Corvid::PrcOverpaymentAnalysis.all.to_a
    assert_equal expected[:analyses], analyses.size, "one analysis row per obligation"
    analyses.each do |analysis|
      assert_equal expected[:recovery_confidence], analysis.recovery_confidence
      assert_nil analysis.medicare_equivalent_cents,
                 "#{expected[:recovery_confidence]} must never produce a Medicare rate"
      assert_nil analysis.overpayment_cents, "no overpayment without a rate"
    end
  end
end
