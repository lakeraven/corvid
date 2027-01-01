# frozen_string_literal: true

require "test_helper"

# Issue #1256: patient_dfn on corvid_prc_obligations becomes patient_identifier via vault.
class TokenizePatientReferenceOnCorvidPrcObligationsTest < ActiveSupport::TestCase
  TENANT = "tnt_pt_tok_migrate"
  FACILITY = "SEA"
  OBL_WITH_DFN = "OBL-2001-MIG-RESOLVED"
  OBL_UNRESOLVED = "OBL-2001-MIG-MISSING"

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

    ActiveRecord::Base.connection.add_column :corvid_prc_obligations, :patient_dfn, :string
    if conn.column_exists?(:corvid_prc_obligations, :patient_identifier)
      Corvid::PrcObligation.reset_column_information
      Corvid::PrcObligation.find_each do |row|
        # Migration backfills patient_identifier from vault; reverse is not supported — leave nil dfn.
        row.update_column(:patient_dfn, nil)
      end
      ActiveRecord::Base.connection.remove_column :corvid_prc_obligations, :patient_identifier
    end
    Corvid::PrcObligation.reset_column_information
  end

  def ensure_post_migration_shape!
    conn = Corvid::PrcObligation.connection
    return if conn.column_exists?(:corvid_prc_obligations, :patient_identifier) &&
              !conn.column_exists?(:corvid_prc_obligations, :patient_dfn)

    if defined?(TokenizePatientReferenceOnCorvidPrcObligations) && conn.column_exists?(:corvid_prc_obligations, :patient_dfn)
      adapter = Corvid::Adapters::MockAdapter.new
      Corvid.configure { |c| c.adapter = adapter }
      with_tenant(TENANT) do
        ActiveRecord::Migration.suppress_messages { TokenizePatientReferenceOnCorvidPrcObligations.new.migrate(:up) }
      end
    end
    Corvid::PrcObligation.reset_column_information
  end

  setup do
    restore_pre_migration_shape!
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
      migration.singleton_class.define_method(:say) { |msg| messages << msg }
      ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
      Corvid::PrcObligation.reset_column_information

      row = Corvid::PrcObligation.find_by!(obligation_id: OBL_UNRESOLVED)
      assert_nil row.patient_identifier
      assert messages.join("\n").match?(/unresolved|99999|1/i),
             "expected migration to report unresolvable count via say"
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

  ensure
    ensure_post_migration_shape!
  end
end