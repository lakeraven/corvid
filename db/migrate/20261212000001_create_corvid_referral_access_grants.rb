# frozen_string_literal: true

# corvid#86: time-limited access for one external grantee on one PRC referral.
# A row is immutable after insert except for a one-way revoke. Nothing in
# this migration issues a grant; a person creates the row. The read gate
# fails closed when no unrevoked, unexpired grant matches.
class CreateCorvidReferralAccessGrants < ActiveRecord::Migration[8.1]
  def change
    create_access_grants_table
    add_access_grant_index
    add_access_grant_checks
  end

  private

  def create_access_grants_table
    create_table :corvid_referral_access_grants do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.string :grantee_identifier, null: false
      t.string :granted_by_identifier, null: false
      t.datetime :expires_at, null: false
      t.datetime :revoked_at
      t.string :revoked_by_identifier

      t.timestamps
    end
  end

  def add_access_grant_index
    add_index :corvid_referral_access_grants,
              [ :tenant_identifier, :prc_referral_id, :grantee_identifier ],
              name: "idx_corvid_access_grants_tenant_referral_grantee"
  end

  def add_access_grant_checks
    add_check_constraint :corvid_referral_access_grants,
      "btrim(grantee_identifier) <> ''",
      name: "corvid_access_grants_grantee_present_check"
    add_check_constraint :corvid_referral_access_grants,
      "btrim(granted_by_identifier) <> ''",
      name: "corvid_access_grants_granted_by_present_check"
    add_check_constraint :corvid_referral_access_grants,
      revoke_pair_sql,
      name: "corvid_access_grants_revoke_pair_check"
  end

  # Both columns null, or both set with a non-blank revoker. A half-written
  # revoke is not a revoked grant and not an open one.
  def revoke_pair_sql
    "(revoked_at IS NULL AND revoked_by_identifier IS NULL) OR " \
      "(revoked_at IS NOT NULL AND revoked_by_identifier IS NOT NULL AND " \
      "btrim(revoked_by_identifier) <> '')"
  end
end
