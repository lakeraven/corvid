# frozen_string_literal: true

require "corvid/patient_tokenizer"

# ADR 0003: corvid_prc_obligations must hold a vault token, not the RPMS
# patient number. Irreversible: the plain number cannot be restored.
class TokenizePatientReferenceOnCorvidPrcObligations < ActiveRecord::Migration[8.1]
  def up
    # Atomic even when run outside the migrator's own DDL transaction.
    connection.transaction(requires_new: true) do
      lock_obligations_table
      rewrite_locked_rows
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end

  private

  def lock_obligations_table
    connection.execute("LOCK TABLE corvid_prc_obligations IN ACCESS EXCLUSIVE MODE")
  end

  def rewrite_locked_rows
    adapter = Corvid.adapter
    rows = obligation_rows
    require_vault_when_needed!(rows, adapter)
    had_patient_numbers = rows.any? { |row| patient_number?(row["patient_dfn"]) }

    add_column :corvid_prc_obligations, :patient_identifier, :string
    report_rewrites(rows, adapter)
    remove_column :corvid_prc_obligations, :patient_dfn
    report_storage_rewrite(had_patient_numbers)
  end

  def require_vault_when_needed!(rows, adapter)
    return unless rows.any? { |row| needs_vault?(row) }
    return if Corvid::PatientTokenizer.vault?(adapter)

    raise Corvid::PatientTokenizer::NoVaultError, "no vault configured"
  end

  def report_rewrites(rows, adapter)
    say "#{carry_over_rows(rows)} obligation row(s) carried over unchanged"
    skipped = rows.count { |row| digit_only_overlay?(row) }
    say "#{skipped} obligation row(s) left without a reference: digit-only overlay value"
    unresolved = tokenize_rows(rows, adapter)
    say "#{unresolved} obligation row(s) left without a patient reference because unresolvable"
  end

  def report_storage_rewrite(had_patient_numbers)
    return unless had_patient_numbers

    # Postgres DROP COLUMN does not rewrite the table: old patient numbers
    # remain in table storage until VACUUM FULL, and backups and WAL taken
    # earlier still hold them.
    say "old patient numbers remain in table storage until VACUUM FULL corvid_prc_obligations " \
        "(Postgres DROP COLUMN does not rewrite the table); backups and WAL taken earlier still hold them"
  end

  def carry_over_rows(rows)
    carried = 0
    rows.each do |row|
      next unless carry_over?(row)

      copy_patient_reference(row["id"])
      carried += 1
    end
    carried
  end

  def tokenize_rows(rows, adapter)
    tokens = {}
    unresolved = 0
    rows.each do |row|
      next if carry_over?(row) || digit_only_overlay?(row)

      dfn = row["patient_dfn"]
      next unless patient_number?(dfn)

      token = token_for(tokens, adapter, row, Corvid::PatientTokenizer.normalize(dfn))
      unresolved += 1 if token.nil?
      write_token(row["id"], token)
    end
    unresolved
  end

  def obligation_rows
    connection.select_all(<<~SQL)
      SELECT id, tenant_identifier, facility_identifier, patient_dfn, source_file, obligation_id
      FROM corvid_prc_obligations
    SQL
  end

  def carry_over?(row)
    return false if digit_only_overlay?(row)

    Corvid::PatientTokenizer.token?(row["patient_dfn"]) || fhir_overlay_provenance?(row)
  end

  def digit_only_overlay?(row)
    fhir_overlay_provenance?(row) && digit_only?(row["patient_dfn"])
  end

  def digit_only?(dfn)
    Corvid::PatientTokenizer.normalize(dfn).match?(/\A\d+\z/)
  end

  def fhir_overlay_provenance?(row)
    source = row["source_file"].to_s
    return false unless source.start_with?("fhir:")

    claim = source.delete_prefix("fhir:")
    row["obligation_id"].to_s.start_with?("FHIR-#{claim}-")
  end

  def needs_vault?(row)
    patient_number?(row["patient_dfn"]) && !carry_over?(row) && !digit_only_overlay?(row)
  end

  def patient_number?(dfn)
    !Corvid::PatientTokenizer.normalize(dfn).empty?
  end

  def token_for(tokens, adapter, row, dfn)
    key = [ row["tenant_identifier"], row["facility_identifier"], dfn ]
    return tokens[key] if tokens.key?(key)

    tokens[key] = Corvid::TenantContext.with_tenant(row["tenant_identifier"]) do
      Corvid::PatientTokenizer.resolve(
        adapter, facility: row["facility_identifier"], local_id: dfn
      )
    end
  end

  def copy_patient_reference(id)
    connection.exec_update(
      "UPDATE corvid_prc_obligations SET patient_identifier = patient_dfn WHERE id = $1",
      "TokenizePatientReference",
      [ bigint_bind("id", id) ]
    )
  end

  def write_token(id, token)
    connection.exec_update(
      "UPDATE corvid_prc_obligations SET patient_identifier = $1 WHERE id = $2",
      "TokenizePatientReference",
      [ string_bind("patient_identifier", token), bigint_bind("id", id) ]
    )
  end

  def string_bind(name, value)
    ActiveRecord::Relation::QueryAttribute.new(name, value, ActiveRecord::Type::String.new)
  end

  def bigint_bind(name, value)
    ActiveRecord::Relation::QueryAttribute.new(name, value, ActiveRecord::Type::BigInteger.new)
  end
end
