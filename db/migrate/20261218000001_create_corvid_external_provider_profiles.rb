# frozen_string_literal: true

# corvid#921 (slice 1 of #153): one row per external provider (an outside
# specialist), a principal separate from staff and patients. The row maps a
# federated OIDC identity, the issuer and subject together, to a profile in a
# tenant. No names or other free text (ADR 0003). A profile grants no access
# by itself.
#
# The issuer, subject and tenant are compared exactly: the pair is unique per
# tenant and none of the three may be blank. The issuer must be an https URL.
class CreateCorvidExternalProviderProfiles < ActiveRecord::Migration[8.1]
  def change
    create_table :corvid_external_provider_profiles do |t|
      t.string :tenant_identifier, null: false
      t.string :identity_issuer, null: false
      t.string :identity_subject, null: false

      t.timestamps
    end

    add_index :corvid_external_provider_profiles,
              [ :tenant_identifier, :identity_issuer, :identity_subject ],
              unique: true,
              name: "idx_corvid_external_provider_profiles_identity"

    add_check_constraint :corvid_external_provider_profiles,
      "btrim(tenant_identifier) <> ''",
      name: "corvid_ext_provider_profiles_tenant_identifier_present_check"
    add_check_constraint :corvid_external_provider_profiles,
      "btrim(identity_issuer) <> ''",
      name: "corvid_ext_provider_profiles_identity_issuer_present_check"
    add_check_constraint :corvid_external_provider_profiles,
      "btrim(identity_subject) <> ''",
      name: "corvid_ext_provider_profiles_identity_subject_present_check"
    add_check_constraint :corvid_external_provider_profiles,
      "identity_issuer LIKE 'https://%'",
      name: "corvid_ext_provider_profiles_identity_issuer_https_check"
  end
end
