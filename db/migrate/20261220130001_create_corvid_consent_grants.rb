# frozen_string_literal: true

# corvid#1192 (part of #336): one row per recorded cross-tenant consent grant.
# The row belongs to the grantor tenant (tenant_identifier) and names the
# grantee tenant, the person (an opaque token), and one purpose. Every grant
# has an end: expires_at is required and must follow granted_at, so there is
# no open-ended consent.
#
# Rows are append-only. The only change a row ever takes is its single
# revocation, which sets revoked_at and revoked_by_identifier together. The
# constraints below hold the revocation pair's shape only, so a half-revoked
# row (a time with no revoker, or the reverse) cannot exist and be read as
# either revoked or not. They do not make a row immutable: that is enforced
# in Corvid::ConsentGrant, not in the database. There are no triggers,
# because the dummy app's schema.rb cannot carry them.
class CreateCorvidConsentGrants < ActiveRecord::Migration[8.1]
  PURPOSES = %w[coordinated_entry medical_care benefits_assistance].freeze

  REVOCATION_CHECK = <<~SQL.squish
    (revoked_at IS NULL AND revoked_by_identifier IS NULL) OR
    (revoked_at IS NOT NULL AND revoked_by_identifier IS NOT NULL AND btrim(revoked_by_identifier) <> '')
  SQL

  def change
    create_table :corvid_consent_grants do |t|
      t.string :tenant_identifier, null: false
      t.string :person_identifier, null: false
      t.string :grantee_tenant_identifier, null: false
      t.string :purpose, null: false
      t.datetime :granted_at, null: false
      t.datetime :expires_at, null: false
      t.string :recorded_by_identifier, null: false
      t.datetime :revoked_at
      t.string :revoked_by_identifier

      t.timestamps
    end

    # The lookup the consent check (a later slice) makes: one grantor, one
    # grantee, one person, one purpose.
    add_index :corvid_consent_grants,
              [ :tenant_identifier, :grantee_tenant_identifier, :person_identifier, :purpose ],
              name: "idx_corvid_consent_grants_lookup"

    add_check_constraint :corvid_consent_grants,
      "purpose IN (#{PURPOSES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_consent_grants_purpose_check"
    add_check_constraint :corvid_consent_grants,
      "btrim(person_identifier) <> ''",
      name: "corvid_consent_grants_person_identifier_present_check"
    add_check_constraint :corvid_consent_grants,
      "btrim(grantee_tenant_identifier) <> ''",
      name: "corvid_consent_grants_grantee_present_check"
    add_check_constraint :corvid_consent_grants,
      "btrim(recorded_by_identifier) <> ''",
      name: "corvid_consent_grants_recorded_by_present_check"
    add_check_constraint :corvid_consent_grants,
      "grantee_tenant_identifier <> tenant_identifier",
      name: "corvid_consent_grants_grantee_not_grantor_check"
    add_check_constraint :corvid_consent_grants,
      "expires_at > granted_at",
      name: "corvid_consent_grants_expires_after_granted_check"
    add_check_constraint :corvid_consent_grants,
      REVOCATION_CHECK,
      name: "corvid_consent_grants_revocation_pair_check"
  end
end
