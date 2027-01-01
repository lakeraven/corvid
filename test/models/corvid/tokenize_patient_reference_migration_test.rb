# frozen_string_literal: true

require "test_helper"

# Issue #1256: patient_dfn on corvid_prc_obligations becomes patient_identifier via vault.
class TokenizePatientReferenceOnCorvidPrcObligationsTest < ActiveSupport::TestCase
  TENANT = "tnt_pt_tok_migrate"
  TENANT_A = "tnt_pt_tok_migrate_a"
  TENANT_B = "tnt_pt_tok_migrate_b"
  FACILITY = "SEA"
  FACILITY_ANC = "ANC"
  OBL_WITH_DFN = "OBL-2001-MIG-RESOLVED"
  OBL_UNRESOLVED = "OBL-2001-MIG-MISSING"
  FHIR_OVERLAY_CLAIM = "clm_synth_overlay_01"
  OBL_FHIR_OVERLAY = "FHIR-#{FHIR_OVERLAY_CLAIM}-1"
  OBL_FHIR_PREFIX_ONLY = "OBL-2001-MIG-PRC"
  OBL_EXISTING_TOKEN = "OBL-2001-MIG-PTOK"
  FHIR_PATIENT_REF = "demo-patient-1"
  EXISTING_VAULT_TOKEN = "pt_01ARZ3NDEKTSV4RRFFQ69S5FAV"
  BIGINT_OBLIGATION_ROW_ID = 2_147_483_648
  OBL_BIGINT_ID = "OBL-2001-MIG-BIGINT-ID"

  MIGRATION_GLOB = File.join(
    Corvid::Engine.root.to_s,
    "db/migrate/*_tokenize_patient_reference_on_corvid_prc_obligations.rb"
  )

  def migration_paths
    Dir[MIGRATION_GLOB]
  end

  def require_migration!
    paths = migration_paths
    flunk "expected migration file matching #{MIGRATION_GLOB}" if paths.empty?

    path = paths.first
    require path unless defined?(TokenizePatientReferenceOnCorvidPrcObligations)
    TokenizePatientReferenceOnCorvidPrcObligations.new
  end

  def restore_pre_migration_shape!
    conn = Corvid::PrcObligation.connection
    return if conn.column_exists?(:corvid_prc_obligations, :patient_dfn)

    if conn.column_exists?(:corvid_prc_obligations, :patient_identifier)
      ActiveRecord::Base.connection.remove_column :corvid_prc_obligations, :patient_identifier
    end
    ActiveRecord::Base.connection.add_column :corvid_prc_obligations, :patient_dfn, :string
    Corvid::PrcObligation.reset_column_information
  end

  def ensure_post_migration_shape!
    begin
      conn = Corvid::PrcObligation.connection
      table = :corvid_prc_obligations
      if conn.column_exists?(table, :patient_identifier) && !conn.column_exists?(table, :patient_dfn)
        Corvid::PrcObligation.reset_column_information
        Corvid::TenantContext.reset!
        return
      end

      if conn.column_exists?(table, :patient_dfn) && migration_paths.any?
        begin
          path = migration_paths.first
          require path unless defined?(TokenizePatientReferenceOnCorvidPrcObligations)
          migration = TokenizePatientReferenceOnCorvidPrcObligations.new
          adapter = Corvid::Adapters::MockAdapter.new
          Corvid.configure { |c| c.adapter = adapter }
          Corvid::TenantContext.reset!
          ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
        rescue StandardError
          # Migration absent or failed mid-run; force post-migration DDL below.
        end
        conn = Corvid::PrcObligation.connection
      end

      unless conn.column_exists?(table, :patient_identifier)
        ActiveRecord::Base.connection.add_column table, :patient_identifier, :string
      end
      if conn.column_exists?(table, :patient_dfn)
        ActiveRecord::Base.connection.remove_column table, :patient_dfn
      end
      Corvid::PrcObligation.reset_column_information
      Corvid::TenantContext.reset!
    ensure
      Corvid::PrcObligation.reset_column_information
    end
  end

  setup do
    restore_pre_migration_shape!
  end

  teardown do
    ensure_post_migration_shape!
  end

  test "up tokenizes patient_dfn through vault into patient_identifier and drops patient_dfn" do
    migration = require_migration!
    adapter = Corvid::Adapters::MockAdapter.new
    Corvid.configure { |c| c.adapter = adapter }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_WITH_DFN,
        patient_dfn: "12345",
        vendor_id: "VEND-MIG",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 20_000,
        paid_amount_cents: 18_000,
        savings_cents: 2_000,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_up.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      expected_token = adapter.resolve_patient(facility: FACILITY, local_id: "12345")

      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      Corvid::PrcObligation.reset_column_information

      refute_includes Corvid::PrcObligation.column_names, "patient_dfn"
      assert_includes Corvid::PrcObligation.column_names, "patient_identifier"

      row = Corvid::PrcObligation.find_by!(obligation_id: OBL_WITH_DFN)
      assert_equal expected_token, row.patient_identifier
    end
  end

  test "up keeps unresolvable rows with nil patient_identifier and reports count" do
    migration = require_migration!
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.mark_unresolvable("99999")
    Corvid.configure { |c| c.adapter = adapter }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_UNRESOLVED,
        patient_dfn: "99999",
        vendor_id: "VEND-MIG",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 10_000,
        paid_amount_cents: 10_000,
        savings_cents: 0,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_unresolved.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      messages = []
      migration.singleton_class.define_method(:say) { |msg, _subitem = false| messages << msg }
      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      Corvid::PrcObligation.reset_column_information

      row = Corvid::PrcObligation.find_by!(obligation_id: OBL_UNRESOLVED)
      assert_nil row.patient_identifier
      joined = messages.join("\n")
      assert joined.match?(/\b1 obligation row.*unresolvable/),
             "expected migration to report unresolvable count via say"
      refute_includes joined, "99999"
    end
  end

  test "up with patient_dfn rows and no vault raises and leaves patient_dfn unchanged" do
    migration = require_migration!
    Corvid.configure { |c| c.adapter = nil }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_WITH_DFN,
        patient_dfn: "12345",
        vendor_id: "VEND-MIG",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 20_000,
        paid_amount_cents: 18_000,
        savings_cents: 2_000,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_no_vault.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      error = assert_raises(StandardError) do
        ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      end
      assert_includes error.message, "no vault configured"

      Corvid::PrcObligation.reset_column_information
      assert_includes Corvid::PrcObligation.column_names, "patient_dfn"
      assert_equal "12345", Corvid::PrcObligation.find_by!(obligation_id: OBL_WITH_DFN).patient_dfn
    end
  end

  test "up runs without vault when no rows carry patient_dfn" do
    migration = require_migration!
    Corvid.configure { |c| c.adapter = nil }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: "OBL-2001-MIG-NODFN",
        patient_dfn: nil,
        vendor_id: "VEND-MIG",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 5_000,
        paid_amount_cents: 5_000,
        savings_cents: 0,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_blank_dfn.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      assert_nothing_raised do
        ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      end
      Corvid::PrcObligation.reset_column_information
      refute_includes Corvid::PrcObligation.column_names, "patient_dfn"
    end
  end

  test "up rolls back column changes when vault raises" do
    migration = require_migration!
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.define_singleton_method(:resolve_patient) do |**|
      raise StandardError, "vault offline"
    end
    Corvid.configure { |c| c.adapter = adapter }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_WITH_DFN,
        patient_dfn: "12345",
        vendor_id: "VEND-MIG",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 20_000,
        paid_amount_cents: 18_000,
        savings_cents: 2_000,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_vault_err.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      assert_raises(StandardError) do
        ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      end

      Corvid::PrcObligation.reset_column_information
      assert_includes Corvid::PrcObligation.column_names, "patient_dfn"
      assert_equal "12345", Corvid::PrcObligation.find_by!(obligation_id: OBL_WITH_DFN).patient_dfn
    end
  end

  test "down is irreversible" do
    migration = require_migration!

    assert_raises(ActiveRecord::IrreversibleMigration) do
      ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    end
  end

  test "up tokenizes each row under its own tenant and facility with no tenant context set" do
    migration = require_migration!
    adapter = Corvid::Adapters::MockAdapter.new
    Corvid.configure { |c| c.adapter = adapter }

    shared_patient_number = "12345"
    row_specs = [
      { tenant: TENANT_A, facility: FACILITY, obligation_id: "OBL-2001-MIG-MT-A-SEA" },
      { tenant: TENANT_A, facility: FACILITY_ANC, obligation_id: "OBL-2001-MIG-MT-A-ANC" },
      { tenant: TENANT_B, facility: FACILITY, obligation_id: "OBL-2001-MIG-MT-B-SEA" }
    ]
    expected_tokens = {}

    row_specs.each do |spec|
      Corvid::TenantContext.with_tenant(spec[:tenant]) do
        Corvid::PrcObligation.create!(
          facility_identifier: spec[:facility],
          obligation_id: spec[:obligation_id],
          patient_dfn: shared_patient_number,
          vendor_id: "VEND-MIG-MT",
          procedure_code: "OFFICE_VISIT_EST",
          service_date: Date.new(2001, 3, 17),
          status: "A",
          billed_amount_cents: 15_000,
          paid_amount_cents: 15_000,
          savings_cents: 0,
          balance_cents: 0,
          currency_iso: "USD",
          fiscal_year: 2001,
          source_file: "migrate_multi_tenant.prc",
          imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
        )
        expected_tokens[spec[:obligation_id]] =
          adapter.resolve_patient(facility: spec[:facility], local_id: shared_patient_number)
      end
    end

    tokens = expected_tokens.values
    assert_equal 3, tokens.uniq.length, "expected three distinct vault tokens for the shared patient number"

    Corvid::TenantContext.reset!
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    Corvid::PrcObligation.reset_column_information

    assert_nil Corvid::TenantContext.current_tenant_identifier

    row_specs.each do |spec|
      row = Corvid::PrcObligation.unscoped.find_by!(obligation_id: spec[:obligation_id])
      assert_equal expected_tokens[spec[:obligation_id]], row.patient_identifier
    end
  end

  test "up keeps fhir overlay rows unchanged without calling vault when adapter is nil" do
    migration = require_migration!
    Corvid.configure { |c| c.adapter = nil }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_FHIR_OVERLAY,
        patient_dfn: FHIR_PATIENT_REF,
        vendor_id: "VEND-MIG-FHIR",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 12_000,
        paid_amount_cents: 12_000,
        savings_cents: 0,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "fhir:#{FHIR_OVERLAY_CLAIM}",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      Corvid::PrcObligation.reset_column_information

      row = Corvid::PrcObligation.find_by!(obligation_id: OBL_FHIR_OVERLAY)
      assert_equal FHIR_PATIENT_REF, row.patient_identifier
    end
  end

  test "up carries over an existing vault-shaped patient_dfn without calling vault when adapter is nil" do
    migration = require_migration!
    Corvid.configure { |c| c.adapter = nil }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_EXISTING_TOKEN,
        patient_dfn: EXISTING_VAULT_TOKEN,
        vendor_id: "VEND-MIG-PTOK",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 8_000,
        paid_amount_cents: 8_000,
        savings_cents: 0,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_existing_token.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      Corvid::PrcObligation.reset_column_information

      row = Corvid::PrcObligation.find_by!(obligation_id: OBL_EXISTING_TOKEN)
      assert_equal EXISTING_VAULT_TOKEN, row.patient_identifier
    end
  end

  test "up vault-tokenizes rows with fhir-prefixed source_file but ordinary prc obligation_id" do
    migration = require_migration!
    adapter = Corvid::Adapters::MockAdapter.new
    Corvid.configure { |c| c.adapter = adapter }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_FHIR_PREFIX_ONLY,
        patient_dfn: "12345",
        vendor_id: "VEND-MIG-FHIR-PREFIX",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 11_000,
        paid_amount_cents: 11_000,
        savings_cents: 0,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "fhir:2001q1.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      expected_token = adapter.resolve_patient(facility: FACILITY, local_id: "12345")

      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      Corvid::PrcObligation.reset_column_information

      row = Corvid::PrcObligation.find_by!(obligation_id: OBL_FHIR_PREFIX_ONLY)
      assert_equal expected_token, row.patient_identifier
      refute_equal "12345", row.patient_identifier
    end

    restore_pre_migration_shape!
    Corvid::PrcObligation.unscoped.delete_all

    migration = require_migration!
    Corvid.configure { |c| c.adapter = nil }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_FHIR_PREFIX_ONLY,
        patient_dfn: "12345",
        vendor_id: "VEND-MIG-FHIR-PREFIX",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 11_000,
        paid_amount_cents: 11_000,
        savings_cents: 0,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "fhir:2001q1.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      error = assert_raises(StandardError) do
        ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      end
      assert_includes error.message, "no vault configured"

      Corvid::PrcObligation.reset_column_information
      assert_includes Corvid::PrcObligation.column_names, "patient_dfn"
      assert_equal "12345", Corvid::PrcObligation.find_by!(obligation_id: OBL_FHIR_PREFIX_ONLY).patient_dfn
    end
  end

  test "up locks corvid_prc_obligations before reading patient_dfn rows" do
    migration = require_migration!
    adapter = Corvid::Adapters::MockAdapter.new
    Corvid.configure { |c| c.adapter = adapter }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_WITH_DFN,
        patient_dfn: "12345",
        vendor_id: "VEND-MIG",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 20_000,
        paid_amount_cents: 18_000,
        savings_cents: 2_000,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_lock_order.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )
    end

    statements = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql]
      statements << sql if sql
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    end

    lock_idx = statements.index { |sql| sql.match?(/LOCK TABLE corvid_prc_obligations IN ACCESS EXCLUSIVE MODE/i) }
    select_idx = statements.index { |sql| sql.match?(/SELECT/i) && sql.match?(/patient_dfn/i) }

    refute_nil lock_idx, "expected LOCK TABLE corvid_prc_obligations IN ACCESS EXCLUSIVE MODE"
    refute_nil select_idx, "expected SELECT mentioning patient_dfn"
    assert lock_idx < select_idx,
           "LOCK TABLE must precede the first SELECT that mentions patient_dfn"
  end

  test "up without vault leaves digit-only fhir overlay patient_dfn ambiguous and reports overlay count" do
    migration = require_migration!
    Corvid.configure { |c| c.adapter = nil }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_FHIR_OVERLAY,
        patient_dfn: "12345",
        vendor_id: "VEND-MIG-FHIR",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 12_000,
        paid_amount_cents: 12_000,
        savings_cents: 0,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "fhir:#{FHIR_OVERLAY_CLAIM}",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      messages = []
      migration.singleton_class.define_method(:say) { |msg, _subitem = false| messages << msg }

      assert_nothing_raised do
        ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      end
      Corvid::PrcObligation.reset_column_information

      row = Corvid::PrcObligation.find_by!(obligation_id: OBL_FHIR_OVERLAY)
      assert_nil row.patient_identifier

      joined = messages.join("\n")
      assert joined.match?(/\b1 obligation row.*overlay/i),
             "expected migration to report ambiguous overlay count via say"
      refute_includes joined, "12345"
      refute joined.match?(/re-?run/i),
             "migration must not advise re-running FHIR overlay ingest"
    end
  end

  test "up tokenizes using facility stripped of surrounding whitespace on stored facility_identifier" do
    migration = require_migration!
    received_facilities = []
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.define_singleton_method(:resolve_patient) do |facility:, local_id:|
      received_facilities << facility
      super(facility: facility, local_id: local_id)
    end
    Corvid.configure { |c| c.adapter = adapter }

    padded_facility = "\u3000SEA\u00A0"
    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: padded_facility,
        obligation_id: OBL_WITH_DFN,
        patient_dfn: "12345",
        vendor_id: "VEND-MIG",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 20_000,
        paid_amount_cents: 18_000,
        savings_cents: 2_000,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_padded_fac.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      expected_token = adapter.resolve_patient(facility: FACILITY, local_id: "12345")
      received_facilities.clear

      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      Corvid::PrcObligation.reset_column_information

      row = Corvid::PrcObligation.find_by!(obligation_id: OBL_WITH_DFN)
      assert_equal expected_token, row.patient_identifier
      assert_equal [ FACILITY ], received_facilities.uniq
    end
  end

  test "up vault resolve receives trimmed patient number when patient_dfn is padded" do
    migration = require_migration!
    received_local_ids = []
    adapter = Corvid::Adapters::MockAdapter.new
    adapter.define_singleton_method(:resolve_patient) do |facility:, local_id:|
      received_local_ids << local_id
      super(facility: facility, local_id: local_id)
    end
    Corvid.configure { |c| c.adapter = adapter }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        facility_identifier: FACILITY,
        obligation_id: OBL_WITH_DFN,
        patient_dfn: "\t12345\u00A0",
        vendor_id: "VEND-MIG",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 20_000,
        paid_amount_cents: 18_000,
        savings_cents: 2_000,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_padded_dfn.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      Corvid::PrcObligation.reset_column_information

      assert_equal [ "12345" ], received_local_ids.uniq
    end
  end

  test "up tokenizes a row whose id exceeds 32-bit integer max" do
    migration = require_migration!
    adapter = Corvid::Adapters::MockAdapter.new
    Corvid.configure { |c| c.adapter = adapter }

    with_tenant(TENANT) do
      Corvid::PrcObligation.create!(
        id: BIGINT_OBLIGATION_ROW_ID,
        facility_identifier: FACILITY,
        obligation_id: OBL_BIGINT_ID,
        patient_dfn: "67890",
        vendor_id: "VEND-MIG",
        procedure_code: "OFFICE_VISIT_EST",
        service_date: Date.new(2001, 3, 17),
        status: "A",
        billed_amount_cents: 20_000,
        paid_amount_cents: 18_000,
        savings_cents: 2_000,
        balance_cents: 0,
        currency_iso: "USD",
        fiscal_year: 2001,
        source_file: "migrate_bigint_id.prc",
        imported_at: Time.zone.local(2001, 3, 17, 12, 0, 0)
      )

      expected_token = adapter.resolve_patient(facility: FACILITY, local_id: "67890")

      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      Corvid::PrcObligation.reset_column_information

      row = Corvid::PrcObligation.unscoped.find(BIGINT_OBLIGATION_ROW_ID)
      assert_equal expected_token, row.patient_identifier
    end
  end
end
