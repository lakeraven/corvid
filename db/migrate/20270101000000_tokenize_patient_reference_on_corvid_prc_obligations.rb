# frozen_string_literal: true

require "corvid/patient_tokenizer"

# ADR 0003: corvid_prc_obligations must hold a vault token, not the RPMS
# patient number. Irreversible: the plain number cannot be restored.
class TokenizePatientReferenceOnCorvidPrcObligations < ActiveRecord::Migration[8.1]
  def up
    adapter = Corvid.adapter
    if rows_needing_vault? && !Corvid::PatientTokenizer.vault?(adapter)
      raise Corvid::PatientTokenizer::NoVaultError, "no vault configured"
    end

    # Atomic even when run outside the migrator's own DDL transaction.
    connection.transaction(requires_new: true) do
      add_column :corvid_prc_obligations, :patient_identifier, :string
      carried = carry_over_rows
      say "#{carried} obligation row(s) carried over unchanged"
      unresolved = tokenize_rows(adapter)
      say "#{unresolved} obligation row(s) left without a patient reference because unresolvable"
      remove_column :corvid_prc_obligations, :patient_dfn
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end

  private

  def rows_needing_vault?
    obligation_rows.any? { |row| needs_vault?(row) }
  end

  def carry_over_rows
    carried = 0
    obligation_rows.each do |row|
      next unless carry_over?(row)

      copy_patient_reference(row["id"])
      carried += 1
    end
    carried
  end

  def tokenize_rows(adapter)
    tokens = {}
    unresolved = 0
    obligation_rows.each do |row|
      next if carry_over?(row)

      dfn = row["patient_dfn"]
      next if dfn.nil? || dfn.to_s.strip.empty?

      token = token_for(tokens, adapter, row, dfn.to_s.strip)
      unresolved += 1 if token.nil?
      write_token(row["id"], token)
    end
    unresolved
  end

  def obligation_rows
    connection.select_all(<<~SQL)
      SELECT id, tenant_identifier, facility_identifier, patient_dfn, source_file
      FROM corvid_prc_obligations
    SQL
  end

  def carry_over?(row)
    row["source_file"].to_s.start_with?("fhir:") ||
      Corvid::PatientTokenizer.token?(row["patient_dfn"])
  end

  def needs_vault?(row)
    dfn = row["patient_dfn"]
    return false if dfn.nil? || dfn.to_s.strip.empty?

    !carry_over?(row)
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
      ActiveRecord::Base.sanitize_sql_array(
        [ "UPDATE corvid_prc_obligations SET patient_identifier = patient_dfn WHERE id = ?", id ]
      )
    )
  end

  def write_token(id, token)
    connection.exec_update(
      ActiveRecord::Base.sanitize_sql_array(
        [ "UPDATE corvid_prc_obligations SET patient_identifier = ? WHERE id = ?", token, id ]
      )
    )
  end
end
