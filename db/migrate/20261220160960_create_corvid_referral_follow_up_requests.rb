# frozen_string_literal: true

# corvid#960 (#1206): a treating provider's follow-up request against an existing PRC
# referral, entered by staff. The diagnosis and service code lists are vaulted
# and only their tokens are kept, so no column holds a code or free text
# (ADR 0003 §1, like corvid_claim_submissions.diagnosis_codes_token).
# Append-only, tenant-scoped. Submitting a request never changes the referral.
# The database checks cover source and urgency (mirroring the model lists,
# ADR 0002) and non-blank identifiers and tokens only, so a row written around
# the model still fails closed on those. Code and token shape, the tenant
# match with the referral, and append-only are enforced by the model, not the
# database.
class CreateCorvidReferralFollowUpRequests < ActiveRecord::Migration[8.1]
  SOURCES = %w[staff_entry].freeze
  URGENCIES = %w[routine urgent asap stat].freeze
  PRESENT_COLUMNS = {
    requesting_provider_identifier: "provider",
    entered_by_identifier: "entered_by",
    service_codes_token: "service_codes_token",
    diagnosis_codes_token: "diagnosis_codes_token"
  }.freeze

  def change
    create_table :corvid_referral_follow_up_requests do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.string :requesting_provider_identifier, null: false
      t.string :entered_by_identifier, null: false
      t.string :source, null: false
      t.string :urgency, null: false
      t.string :service_codes_token, null: false
      t.string :diagnosis_codes_token, null: false
      t.datetime :submitted_at, null: false

      t.timestamps
    end

    add_index :corvid_referral_follow_up_requests,
              [ :tenant_identifier, :prc_referral_id ],
              name: "idx_corvid_follow_up_requests_tenant_referral"

    add_check_constraint :corvid_referral_follow_up_requests,
      "source IN (#{SOURCES.map { |s| "'#{s}'" }.join(',')})",
      name: "corvid_follow_up_requests_source_check"
    add_check_constraint :corvid_referral_follow_up_requests,
      "urgency IN (#{URGENCIES.map { |s| "'#{s}'" }.join(',')})",
      name: "corvid_follow_up_requests_urgency_check"
    PRESENT_COLUMNS.each do |column, label|
      add_check_constraint :corvid_referral_follow_up_requests,
        "btrim(#{column}) <> ''",
        name: "corvid_follow_up_requests_#{label}_present_check"
    end
  end
end
