# frozen_string_literal: true

# corvid#1163: one tenant-scoped census row per stay. Tokens only; no ADT payload.
class CreateCorvidCensusEntries < ActiveRecord::Migration[8.1]
  def change
    create_table :corvid_census_entries do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier, null: false
      t.string :unit
      t.string :stay_identifier, null: false
      t.string :provider_token, null: false
      t.string :role, null: false
      t.string :patient_token, null: false
      t.string :coverage_token
      t.date :admitted_on, null: false
      t.date :discharged_on
      t.timestamps
    end
    add_index :corvid_census_entries, [ :tenant_identifier, :stay_identifier ],
              unique: true, name: "idx_corvid_census_entries_tenant_stay"
    add_index :corvid_census_entries, [ :tenant_identifier, :provider_token ],
              name: "idx_corvid_census_entries_tenant_provider"
    add_checks
  end
  private

  def add_checks
    vault = "^[a-z]{2,4}_[A-Za-z0-9-]{1,128}$"
    provider = "^[a-z]{2,4}[_-][A-Za-z0-9_-]{1,128}$"
    add_check_constraint :corvid_census_entries, "role IN ('attending','consulting')",
                         name: "corvid_census_entries_role_check"
    add_check_constraint :corvid_census_entries,
                         "provider_token ~ '#{provider}' AND provider_token ~ '[0-9]'",
                         name: "corvid_census_entries_provider_token_shape_check"
    add_check_constraint :corvid_census_entries, "patient_token ~ '#{vault}'",
                         name: "corvid_census_entries_patient_token_shape_check"
    add_check_constraint :corvid_census_entries,
                         "coverage_token IS NULL OR coverage_token ~ '#{vault}'",
                         name: "corvid_census_entries_coverage_token_shape_check"
    add_check_constraint :corvid_census_entries,
                         "discharged_on IS NULL OR discharged_on >= admitted_on",
                         name: "corvid_census_entries_discharge_on_or_after_admit_check"
  end
end
