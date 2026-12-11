# frozen_string_literal: true

# corvid#84: one row per practitioner a tenant may refer to.
# specialty_code and accepts_ihs_chs are null when unknown; null is never
# a match or a refusal. practitioner_identifier is an opaque adapter token.
class CreateCorvidNetworkProviders < ActiveRecord::Migration[8.1]
  def change
    create_table :corvid_network_providers do |t|
      t.string :tenant_identifier, null: false
      t.string :practitioner_identifier, null: false
      t.string :specialty_code
      t.boolean :accepts_ihs_chs

      t.timestamps
    end

    add_index :corvid_network_providers,
              [ :tenant_identifier, :practitioner_identifier ],
              unique: true,
              name: "idx_corvid_network_providers_tenant_practitioner"

    add_check_constraint :corvid_network_providers,
      "btrim(practitioner_identifier) <> ''",
      name: "corvid_network_providers_practitioner_present_check"
    add_check_constraint :corvid_network_providers,
      "btrim(tenant_identifier) <> ''",
      name: "corvid_network_providers_tenant_present_check"
    add_check_constraint :corvid_network_providers,
      "specialty_code IS NULL OR btrim(specialty_code) <> ''",
      name: "corvid_network_providers_specialty_code_check"
  end
end
