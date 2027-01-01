# frozen_string_literal: true

require "test_helper"
require "stringio"
class Corvid::PrcImporterPatientTokenTest < ActiveSupport::TestCase
  TENANT = "tnt_prc_pt_tok_importer"
  FACILITY = "SEA"
  NBSP = "\u00A0"
  IDEO_SPACE = "\u3000"
  EXPORT_DATE = "20010317"
  DFN_RESOLVABLE = "12345"
  DFN_UNRESOLVABLE = "99999"
  OBL_RESOLVED = "OBL-2001-PTOK-R01"
  OBL_UNRESOLVED = "OBL-2001-PTOK-U01"
  OBL_REIMPORT = "OBL-2001-PTOK-RI1"

  SKIPPED_VALUE_COLUMNS = %w[
    id created_at updated_at imported_at received_at generated_at recorded_at
    synced_at submitted_at processed_at completed_at deleted_at locked_at
    published_at expires_at effective_at resolved_at closed_at opened_at
  ].freeze

  def build_export(facility: FACILITY, obligation_rows:, payment_rows: [])
    ob_lines = obligation_rows.map do |row|
      oid, dfn, vendor, proc_code, svc_date, status, billed, paid, savings, balance, fy = row
      dfn_field = dfn.nil? ? "" : dfn.to_s
      "O^#{oid}^#{dfn_field}^#{vendor}^#{proc_code}^#{svc_date}^#{status}^#{billed}^#{paid}^#{savings}^#{balance}^#{fy}"
    end
    oblig_count = obligation_rows.size
    patient_count = obligation_rows.count { |r| r[1].present? }
    pay_count = payment_rows.size
    total_paid = payment_rows.sum { |p| BigDecimal(p[4].to_s) }
    trailer = "T^#{oblig_count}^#{patient_count}^#{pay_count}^#{format('%.2f', total_paid)}^0.00"
    ([ "H^PRC_EXPORT^#{facility}^#{EXPORT_DATE}^1" ] + ob_lines + payment_rows + [ trailer ]).join("\n")
  end

  def default_obligation(oid, dfn: DFN_RESOLVABLE)
    [ oid, dfn, "VEND-PTOK-01", "OFFICE_VISIT_EST", EXPORT_DATE, "A",
      "200.00", "180.00", "20.00", "0.00", "2001" ]
  end

  def import!(export, source_file:, adapter: Corvid.adapter)
    Corvid::PrcImporter.import(export, source_file: source_file, adapter: adapter)
  end

  def assert_no_literal_in_corvid_tables(literal)
    conn = ActiveRecord::Base.connection
    conn.tables.grep(/\Acorvid_/).sort.each do |table|
      columns = conn.columns(table)
      columns.each do |column|
        name = column.name
        next if SKIPPED_VALUE_COLUMNS.include?(name)
        next if name.end_with?("_at")
        next if name.end_with?("_id") && column.type == :integer

        conn.select_rows("SELECT #{conn.quote_column_name(name)} FROM #{conn.quote_table_name(table)}").each do |(value)|
          next if value.nil?

          str = value.to_s
          refute_includes str, literal,
                          "expected no #{literal.inspect} in #{table}.#{name}, got #{str.inspect}"
        end
      end
    end
  end

  def capture_logs_and_sql
    log_io = StringIO.new
    previous_logger = Rails.logger
    Rails.logger = ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new(log_io))

    sql_fragments = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_, _, _, _, payload|
      next if payload[:name] == "SCHEMA"

      sql_fragments << payload[:sql].to_s
      Array(payload[:binds]).each do |bind|
        val = bind.respond_to?(:value) ? bind.value : bind
        sql_fragments << val.to_s unless val.nil?
      end
    end

    begin
      yield
      [ log_io.string, sql_fragments.join("\n") ]
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
      Rails.logger = previous_logger
    end
  end

  test "stores patient_identifier vault token and never persists or logs the plain DFN" do
    adapter = Corvid::Adapters::MockAdapter.new
    export = build_export(obligation_rows: [ default_obligation(OBL_RESOLVED) ])

    with_tenant(TENANT) do
      log_text, sql_text = capture_logs_and_sql do
        result = import!(export, source_file: "ptok_resolved.prc", adapter: adapter)
        assert_equal 0, result[:unresolved_patients]
      end

      obligation = Corvid::PrcObligation.find_by!(obligation_id: OBL_RESOLVED)
      assert obligation.respond_to?(:patient_identifier), "expected patient_identifier column"
      refute obligation.attributes.key?("patient_dfn"), "patient_dfn must not be written"
      assert_match(/\Apt_/, obligation.patient_identifier.to_s)

      refute_includes log_text, DFN_RESOLVABLE
      refute_includes sql_text, DFN_RESOLVABLE
      assert_no_literal_in_corvid_tables(DFN_RESOLVABLE)
    end
  end

  test "two obligations sharing one unresolvable patient number count unresolved_patients per stored row" do
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.mark_unresolvable(DFN_UNRESOLVABLE)
    export = build_export(
      obligation_rows: [
        default_obligation("OBL-2001-PTOK-U-A", dfn: DFN_UNRESOLVABLE),
        default_obligation("OBL-2001-PTOK-U-B", dfn: DFN_UNRESOLVABLE)
      ]
    )

    with_tenant(TENANT) do
      result = import!(export, source_file: "ptok_two_unresolved_same_dfn.prc", adapter: adapter)
      assert_equal 2, result[:unresolved_patients]

      assert_nil Corvid::PrcObligation.find_by!(obligation_id: "OBL-2001-PTOK-U-A").patient_identifier
      assert_nil Corvid::PrcObligation.find_by!(obligation_id: "OBL-2001-PTOK-U-B").patient_identifier
    end
  end

  test "unresolvable patient number stores nil patient_identifier and counts unresolved_patients" do
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.mark_unresolvable(DFN_UNRESOLVABLE)
    export = build_export(obligation_rows: [ default_obligation(OBL_UNRESOLVED, dfn: DFN_UNRESOLVABLE) ])

    with_tenant(TENANT) do
      result = import!(export, source_file: "ptok_unresolved.prc", adapter: adapter)
      assert_equal 1, result[:unresolved_patients]

      obligation = Corvid::PrcObligation.find_by!(obligation_id: OBL_UNRESOLVED)
      assert_nil obligation.patient_identifier
    end
  end

  test "blank patient number does not call vault and counts rows_missing_patient_number" do
    export = build_export(obligation_rows: [ default_obligation("OBL-2001-PTOK-BLK1", dfn: "") ])
    adapter = Corvid::Adapters::MockAdapter.new
    calls = 0
    adapter.define_singleton_method(:resolve_patient) do |**|
      calls += 1
      raise "vault must not be called for blank patient numbers"
    end

    with_tenant(TENANT) do
      result = import!(export, source_file: "ptok_blank_pt.prc", adapter: adapter)
      assert_equal 0, calls, "vault must not be called for blank patient numbers"
      assert_equal 1, result[:rows_missing_patient_number]

      obligation = Corvid::PrcObligation.find_by!(obligation_id: "OBL-2001-PTOK-BLK1")
      assert_nil obligation.patient_identifier
    end
  end

  test "logs unresolved and missing-patient counts once without id or DFN values" do
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.mark_unresolvable(DFN_UNRESOLVABLE)
    export = build_export(
      obligation_rows: [
        default_obligation(OBL_UNRESOLVED, dfn: DFN_UNRESOLVABLE),
        default_obligation("OBL-2001-PTOK-BLK2", dfn: "")
      ]
    )

    with_tenant(TENANT) do
      log_text, = capture_logs_and_sql do
        import!(export, source_file: "ptok_counts.prc", adapter: adapter)
      end

      warn_lines = log_text.lines.grep(/\[PrcImporter\].*unresolved_patients|rows_missing_patient_number/i)
      assert_equal 1, warn_lines.size, "expected one summary log line, got:\n#{log_text}"
      assert_includes warn_lines.first, "ptok_counts.prc"
      assert_includes warn_lines.first, "unresolved_patients=1"
      assert_includes warn_lines.first, "rows_missing_patient_number=1"
      refute_includes warn_lines.first, DFN_UNRESOLVABLE
      refute_includes warn_lines.first, OBL_UNRESOLVED
    end
  end

  test "resolves all patients before the first obligation write" do
    adapter = Corvid::Adapters::MockAdapter.new
    phase = { insert_seen: false, resolution_after_write: false }

    adapter.define_singleton_method(:resolve_patient) do |facility:, local_id:|
      phase[:resolution_after_write] = true if phase[:insert_seen]
      super(facility: facility, local_id: local_id)
    end

    export = build_export(
      obligation_rows: [
        default_obligation("OBL-2001-PTOK-ORD1", dfn: "11111"),
        default_obligation("OBL-2001-PTOK-ORD2", dfn: "22222")
      ]
    )

    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_, _, _, _, payload|
      next if payload[:name] == "SCHEMA"
      next unless payload[:sql].to_s.match?(/INSERT INTO "corvid_prc_obligations"/i)

      phase[:insert_seen] = true
    end

    with_tenant(TENANT) do
      import!(export, source_file: "ptok_order.prc", adapter: adapter)
      refute phase[:resolution_after_write],
             "vault resolve_patient must not run after the first obligation insert"
    end
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if defined?(subscriber) && subscriber
  end

  test "import with nil adapter raises NoVaultError and writes nothing" do
    export = build_export(obligation_rows: [ default_obligation(OBL_RESOLVED) ])

    with_tenant(TENANT) do
      error = assert_raises(Corvid::PrcImporter::NoVaultError) do
        import!(export, source_file: "ptok_no_vault_nil.prc", adapter: nil)
      end
      assert_includes error.message, "no vault configured"
      assert_equal 0, Corvid::PrcObligation.count
      assert_equal 0, Corvid::PrcPayment.count
    end
  end

  test "import with adapter raising UnsupportedOperation on resolve_patient raises NoVaultError" do
    export = build_export(obligation_rows: [ default_obligation(OBL_RESOLVED) ])
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.define_singleton_method(:resolve_patient) do |**|
      raise Corvid::Adapters::UnsupportedOperation.new(
        "resolve_patient not implemented", port: :vault, operation: :resolve_patient
      )
    end

    with_tenant(TENANT) do
      error = assert_raises(Corvid::PrcImporter::NoVaultError) do
        import!(export, source_file: "ptok_no_vault_unsupported.prc", adapter: adapter)
      end
      assert_includes error.message, "no vault configured"
      assert_equal 0, Corvid::PrcObligation.count
    end
  end

  test "import with Base adapter raises NoVaultError and writes nothing" do
    export = build_export(obligation_rows: [ default_obligation(OBL_RESOLVED) ])
    vaultless = Corvid::Adapters::Base.new

    with_tenant(TENANT) do
      error = assert_raises(Corvid::PrcImporter::NoVaultError) do
        import!(export, source_file: "ptok_no_vault_base.prc", adapter: vaultless)
      end
      assert_includes error.message, "no vault configured"
      assert_equal 0, Corvid::PrcObligation.count
    end
  end

  test "import refuses when export has no patient numbers but vault is missing" do
    export = build_export(obligation_rows: [ default_obligation("OBL-2001-PTOK-NDFN", dfn: "") ])

    with_tenant(TENANT) do
      assert_raises(Corvid::PrcImporter::NoVaultError) do
        import!(export, source_file: "ptok_no_vault_empty_rows.prc", adapter: nil)
      end
      assert_equal 0, Corvid::PrcObligation.count
    end
  end

  test "vault runtime error raises VaultError without DFN in message or cause" do
    export = build_export(obligation_rows: [ default_obligation(OBL_RESOLVED) ])
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.define_singleton_method(:resolve_patient) do |facility:, local_id:|
      raise StandardError, "backend unavailable for #{local_id}"
    end

    with_tenant(TENANT) do
      error = assert_raises(Corvid::PrcImporter::VaultError) do
        import!(export, source_file: "ptok_vault_err.prc", adapter: adapter)
      end
      refute_includes error.message, DFN_RESOLVABLE
      assert_nil error.cause
      assert_equal 0, Corvid::PrcObligation.count
    end
  end

  test "patient number with surrounding spaces is trimmed before vault resolve_patient" do
    adapter = Corvid::Adapters::MockAdapter.new
    received_local_ids = []
    adapter.define_singleton_method(:resolve_patient) do |facility:, local_id:|
      received_local_ids << local_id
      super(facility: facility, local_id: local_id)
    end
    export = build_export(obligation_rows: [ default_obligation("OBL-2001-PTOK-TRIM", dfn: " 12345 ") ])

    with_tenant(TENANT) do
      import!(export, source_file: "ptok_trim_dfn.prc", adapter: adapter)
      assert_equal [ "12345" ], received_local_ids
    end
  end

  test "invalid vault token answer raises VaultError and writes nothing" do
    invalid_tokens = [
      "not_a_token", "pt_", "pt_#{DFN_RESOLVABLE}",
      "pt_SEA_12345", "pt_012345", "pt_12345 ", "pt_00000000000000000000012345"
    ]
    invalid_tokens.each do |bad_token|
      adapter = Corvid::Adapters::MockAdapter.new
      adapter.define_singleton_method(:resolve_patient) { |**| bad_token }
      export = build_export(obligation_rows: [ default_obligation("OBL-2001-PTOK-INV-#{bad_token.length}") ])

      with_tenant(TENANT) do
        assert_raises(Corvid::PrcImporter::VaultError) do
          import!(export, source_file: "ptok_bad_token.prc", adapter: adapter)
        end
        assert_equal 0, Corvid::PrcObligation.count
      end
    end
  end

  test "re-import keeps the same patient_identifier token" do
    adapter = Corvid::Adapters::MockAdapter.new
    export = build_export(obligation_rows: [ default_obligation(OBL_REIMPORT) ])

    with_tenant(TENANT) do
      import!(export, source_file: "ptok_reimport_a.prc", adapter: adapter)
      first_token = Corvid::PrcObligation.find_by!(obligation_id: OBL_REIMPORT).patient_identifier

      import!(export, source_file: "ptok_reimport_b.prc", adapter: adapter)
      second_token = Corvid::PrcObligation.find_by!(obligation_id: OBL_REIMPORT).patient_identifier
      assert_equal first_token, second_token
      assert_equal 1, Corvid::PrcObligation.where(obligation_id: OBL_REIMPORT).count
    end
  end

  test "re-import overwrites stale patient_identifier when vault later returns nil" do
    adapter = Corvid::Adapters::MockAdapter.new
    export = build_export(obligation_rows: [ default_obligation(OBL_REIMPORT) ])

    with_tenant(TENANT) do
      import!(export, source_file: "ptok_stale_a.prc", adapter: adapter)
      refute_nil Corvid::PrcObligation.find_by!(obligation_id: OBL_REIMPORT).patient_identifier

      adapter.mark_unresolvable(DFN_RESOLVABLE)
      result = import!(export, source_file: "ptok_stale_b.prc", adapter: adapter)
      assert_equal 1, result[:unresolved_patients]
      assert_nil Corvid::PrcObligation.find_by!(obligation_id: OBL_REIMPORT).patient_identifier
    end
  end

  test "two header lines naming different facilities raise MalformedExportError before vault is called" do
    ob_line = "O^#{OBL_RESOLVED}^#{DFN_RESOLVABLE}^VEND-PTOK-01^OFFICE_VISIT_EST^#{EXPORT_DATE}^A^200.00^180.00^20.00^0.00^2001"
    trailer = "T^1^1^0^0.00^0.00"
    export = [
      "H^PRC_EXPORT^SEA^#{EXPORT_DATE}^1",
      "H^PRC_EXPORT^ANC^#{EXPORT_DATE}^1",
      ob_line,
      trailer
    ].join("\n")
    adapter = Corvid::Adapters::MockAdapter.new
    calls = 0
    adapter.define_singleton_method(:resolve_patient) do |**|
      calls += 1
      "pt_should_not_run"
    end

    with_tenant(TENANT) do
      assert_raises(Corvid::PrcImporter::MalformedExportError) do
        import!(export, source_file: "ptok_two_headers_diff_fac.prc", adapter: adapter)
      end
      assert_equal 0, calls
      assert_equal 0, Corvid::PrcObligation.count
    end
  end

  test "two header lines with the same facility still import" do
    adapter = Corvid::Adapters::MockAdapter.new
    ob_line = "O^#{OBL_RESOLVED}^#{DFN_RESOLVABLE}^VEND-PTOK-01^OFFICE_VISIT_EST^#{EXPORT_DATE}^A^200.00^180.00^20.00^0.00^2001"
    trailer = "T^1^1^0^0.00^0.00"
    export = [
      "H^PRC_EXPORT^#{FACILITY}^#{EXPORT_DATE}^1",
      "H^PRC_EXPORT^#{FACILITY}^#{EXPORT_DATE}^1",
      ob_line,
      trailer
    ].join("\n")

    with_tenant(TENANT) do
      result = import!(export, source_file: "ptok_two_headers_same_fac.prc", adapter: adapter)
      assert_equal 0, result[:unresolved_patients]
      assert_equal 1, Corvid::PrcObligation.where(obligation_id: OBL_RESOLVED).count
      assert_match(/\Apt_/, Corvid::PrcObligation.find_by!(obligation_id: OBL_RESOLVED).patient_identifier.to_s)
    end
  end

  test "blank facility header raises MalformedExportError before vault is called" do
    export = build_export(facility: "", obligation_rows: [ default_obligation(OBL_RESOLVED) ])
    adapter = Corvid::Adapters::MockAdapter.new
    calls = 0
    adapter.define_singleton_method(:resolve_patient) do |**|
      calls += 1
      "pt_should_not_run"
    end

    with_tenant(TENANT) do
      assert_raises(Corvid::PrcImporter::MalformedExportError) do
        import!(export, source_file: "ptok_blank_fac.prc", adapter: adapter)
      end
      assert_equal 0, calls
      assert_equal 0, Corvid::PrcObligation.count
    end
  end

  test "last-record-wins dedup counts unresolved patient once" do
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.mark_unresolvable(DFN_UNRESOLVABLE)
    rows = [
      default_obligation("OBL-2001-PTOK-DUP-U", dfn: DFN_UNRESOLVABLE),
      default_obligation("OBL-2001-PTOK-DUP-U", dfn: DFN_UNRESOLVABLE)
    ]
    export = build_export(obligation_rows: rows)

    with_tenant(TENANT) do
      result = import!(export, source_file: "ptok_dup_unresolved.prc", adapter: adapter)
      assert_equal 1, result[:unresolved_patients]
      assert_equal 1, Corvid::PrcObligation.where(obligation_id: "OBL-2001-PTOK-DUP-U").count
    end
  end

  test "defaults adapter keyword to Corvid.adapter" do
    export = build_export(obligation_rows: [ default_obligation("OBL-2001-PTOK-DEF1") ])
    global = Corvid::Adapters::MockAdapter.new
    Corvid.configure { |c| c.adapter = global }

    with_tenant(TENANT) do
      Corvid::PrcImporter.import(export, source_file: "ptok_default_adapter.prc")
      obligation = Corvid::PrcObligation.find_by!(obligation_id: "OBL-2001-PTOK-DEF1")
      expected = with_tenant(TENANT) { global.resolve_patient(facility: FACILITY, local_id: DFN_RESOLVABLE) }
      assert_equal expected, obligation.patient_identifier
    end
  end

  test "padded facility header normalizes before vault and stored facility_identifier" do
    padded_facility = "#{IDEO_SPACE}#{FACILITY}#{NBSP}"
    received = []
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.define_singleton_method(:resolve_patient) do |facility:, local_id:|
      received << { facility: facility, local_id: local_id }
      super(facility: facility, local_id: local_id)
    end
    export = build_export(
      facility: padded_facility,
      obligation_rows: [ default_obligation("OBL-2001-PTOK-NFAC") ]
    )

    with_tenant(TENANT) do
      import!(export, source_file: "ptok_norm_fac.prc", adapter: adapter)
      obligation = Corvid::PrcObligation.find_by!(obligation_id: "OBL-2001-PTOK-NFAC")
      assert_equal FACILITY, obligation.facility_identifier
      assert_equal 1, received.size
      assert_equal FACILITY, received.first[:facility]
      assert_equal DFN_RESOLVABLE, received.first[:local_id]
    end
  end

  test "two header lines differing only in surrounding whitespace import without conflict" do
    adapter = Corvid::Adapters::MockAdapter.new
    ob_line = "O^#{OBL_RESOLVED}^#{DFN_RESOLVABLE}^VEND-PTOK-01^OFFICE_VISIT_EST^#{EXPORT_DATE}^A^200.00^180.00^20.00^0.00^2001"
    trailer = "T^1^1^0^0.00^0.00"
    export = [
      "H^PRC_EXPORT^#{FACILITY}^#{EXPORT_DATE}^1",
      "H^PRC_EXPORT^#{FACILITY}#{NBSP}^#{EXPORT_DATE}^1",
      ob_line,
      trailer
    ].join("\n")

    with_tenant(TENANT) do
      result = import!(export, source_file: "ptok_ws_headers_same_fac.prc", adapter: adapter)
      assert_equal 0, result[:unresolved_patients]
      obligation = Corvid::PrcObligation.find_by!(obligation_id: OBL_RESOLVED)
      assert_equal FACILITY, obligation.facility_identifier
    end
  end

  test "whitespace-only facility header raises MalformedExportError before vault is called" do
    whitespace_only_facility = "#{NBSP}\t#{IDEO_SPACE}"
    export = build_export(
      facility: whitespace_only_facility,
      obligation_rows: [ default_obligation(OBL_RESOLVED) ]
    )
    adapter = Corvid::Adapters::MockAdapter.new
    calls = 0
    adapter.define_singleton_method(:resolve_patient) do |**|
      calls += 1
      "pt_should_not_run"
    end

    with_tenant(TENANT) do
      assert_raises(Corvid::PrcImporter::MalformedExportError) do
        import!(export, source_file: "ptok_ws_only_fac.prc", adapter: adapter)
      end
      assert_equal 0, calls
      assert_equal 0, Corvid::PrcObligation.count
    end
  end

  test "re-import with SEA then padded SEA keeps the same patient_identifier token" do
    adapter = Corvid::Adapters::MockAdapter.new
    export_plain = build_export(obligation_rows: [ default_obligation(OBL_REIMPORT) ])
    export_padded = build_export(
      facility: "#{FACILITY}#{NBSP}",
      obligation_rows: [ default_obligation(OBL_REIMPORT) ]
    )

    with_tenant(TENANT) do
      import!(export_plain, source_file: "ptok_fac_stable_a.prc", adapter: adapter)
      first_token = Corvid::PrcObligation.find_by!(obligation_id: OBL_REIMPORT).patient_identifier

      import!(export_padded, source_file: "ptok_fac_stable_b.prc", adapter: adapter)
      second_token = Corvid::PrcObligation.find_by!(obligation_id: OBL_REIMPORT).patient_identifier

      assert_equal first_token, second_token
      assert_equal FACILITY, Corvid::PrcObligation.find_by!(obligation_id: OBL_REIMPORT).facility_identifier
    end
  end

  test "PatientTokenizer.resolve strips surrounding whitespace from facility argument" do
    adapter = Corvid::Adapters::MockAdapter.new
    received_facilities = []
    adapter.define_singleton_method(:resolve_patient) do |facility:, local_id:|
      received_facilities << facility
      super(facility: facility, local_id: local_id)
    end
    padded_facility = "\u3000#{FACILITY}\u00A0"

    with_tenant(TENANT) do
      token = Corvid::PatientTokenizer.resolve(
        adapter, facility: padded_facility, local_id: DFN_RESOLVABLE
      )
      assert_match(/\Apt_/, token.to_s)
      assert_equal [ FACILITY ], received_facilities
    end
  end
end
