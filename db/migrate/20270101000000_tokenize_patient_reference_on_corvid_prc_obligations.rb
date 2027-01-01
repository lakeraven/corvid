# frozen_string_literal: true

require "corvid/patient_tokenizer"

# ADR 0003: corvid_prc_obligations must hold a vault token, not the RPMS
# patient number. Irreversible: the plain number cannot be restored.
class TokenizePatientReferenceOnCorvidPrcObligations < ActiveRecord::Migration[8.1]
  def up
    adapter = Corvid.adapter
    if rows_with_patient_number? && !Corvid::PatientTokenizer.vault?(adapter)
      raise Corvid::PatientTokenizer::NoVaultError, "no vault configured"
    end

    # Atomic even when run outside the migrator's own DDL transaction.
    connection.transaction(requires_new: true) do
      add_column :corvid_prc_obligations, :patient_identifier, :string
      unresolved = tokenize_rows(adapter)
      say "#{unresolved} obligation row(s) left without a patient reference because unresolvable"
      remove_column :corvid_prc_obligations, :patient_dfn
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end

  private

  def rows_with_patient_number?
    connection.select_value(<<~SQL).present?
      SELECT 1 FROM corvid_prc_obligations
      WHERE patient_dfn IS NOT NULL AND BTRIM(patient_dfn) <> ''
      LIMIT 1
    SQL
  end

  def tokenize_rows(adapter)
    tokens = {}
    unresolved = 0
    obligation_rows.each do |row|
      dfn = row["patient_dfn"]
      next if dfn.nil? || dfn.to_s.strip.empty?

      token = token_for(tokens, adapter, row, dfn.to_s)
      unresolved += 1 if token.nil?
      write_token(row["id"], token)
    end
    unresolved
  end

  def obligation_rows
    connection.select_all(<<~SQL)
      SELECT id, tenant_identifier, facility_identifier, patient_dfn
      FROM corvid_prc_obligations
    SQL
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

  def write_token(id, token)
    connection.exec_update(
      ActiveRecord::Base.sanitize_sql_array(
        [ "UPDATE corvid_prc_obligations SET patient_identifier = ? WHERE id = ?", token, id ]
      )
    )
  end
end
