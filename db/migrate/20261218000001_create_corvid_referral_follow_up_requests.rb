# frozen_string_literal: true

# corvid#960: a treating provider's follow-up request against an existing PRC
# referral, entered by staff. Codes and vault tokens only (no free-text
# column), append-only, tenant-scoped. Submitting a request never changes the
# referral. The checks mirror the model lists so a row written around the
# model still fails closed (ADR 0002).
class CreateCorvidReferralFollowUpRequests < ActiveRecord::Migration[8.1]
  SOURCES = %w[staff_entry].freeze
  URGENCIES = %w[routine urgent asap stat].freeze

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
      t.string :service_codes, array: true, null: false, default: []
      t.string :diagnosis_codes, array: true, null: false, default: []
      t.string :record_tokens, array: true, null: false, default: []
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
    add_check_constraint :corvid_referral_follow_up_requests,
      "btrim(requesting_provider_identifier) <> ''",
      name: "corvid_follow_up_requests_provider_present_check"
    add_check_constraint :corvid_referral_follow_up_requests,
      "btrim(entered_by_identifier) <> ''",
      name: "corvid_follow_up_requests_entered_by_present_check"
    add_check_constraint :corvid_referral_follow_up_requests,
      "cardinality(service_codes) BETWEEN 1 AND 25",
      name: "corvid_follow_up_requests_service_codes_count_check"
    add_check_constraint :corvid_referral_follow_up_requests,
      "cardinality(diagnosis_codes) BETWEEN 1 AND 12",
      name: "corvid_follow_up_requests_diagnosis_codes_count_check"
    add_check_constraint :corvid_referral_follow_up_requests,
      "cardinality(record_tokens) <= 50",
      name: "corvid_follow_up_requests_record_tokens_count_check"
  end
end
