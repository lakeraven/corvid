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

    # PostgreSQL's \S follows the database's ctype locale, so it is a
    # backstop for ASCII whitespace. The model's [[:space:]] rule is the
    # primary check. A specialty may be null; a present code has no
    # surrounding whitespace. Backslashes are escaped once for the Ruby
    # string.
    add_check_constraint :corvid_network_providers,
      "practitioner_identifier ~ '^\\S(.*\\S)?$'",
      name: "corvid_network_providers_practitioner_present_check"
    add_check_constraint :corvid_network_providers,
      "tenant_identifier ~ '\\S'",
      name: "corvid_network_providers_tenant_present_check"
    add_check_constraint :corvid_network_providers,
      "specialty_code IS NULL OR specialty_code ~ '^\\S(.*\\S)?$'",
      name: "corvid_network_providers_specialty_code_check"
  end
end
