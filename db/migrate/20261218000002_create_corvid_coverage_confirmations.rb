# frozen_string_literal: true

# corvid#963: one append-only audit row per PRC coverage confirmation
# answered to an outside facility. Minimum necessary: the row holds who
# asked, how they looked the referral up, the service and date asked
# about, and the answer with its reason code. There is deliberately no
# column for a patient name, date of birth, patient identifier or
# authorization number. prc_referral_id is set only when exactly one
# referral determined the answer.
class CreateCorvidCoverageConfirmations < ActiveRecord::Migration[8.1]
  ANSWERS = %w[covered pending not_covered could_not_determine].freeze
  LOOKUP_METHODS = %w[authorization_number patient_and_date_of_birth unspecified].freeze

  def change
    create_table :corvid_coverage_confirmations do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :requested_by_identifier, null: false
      t.string :requesting_organization_identifier, null: false
      t.string :lookup_method, null: false
      t.string :service_code
      t.date :service_date
      t.string :answer, null: false
      t.string :reason, null: false
      t.references :prc_referral,
                    foreign_key: { to_table: :corvid_prc_referrals }

      t.timestamps
    end

    add_index :corvid_coverage_confirmations,
              [ :tenant_identifier, :created_at ],
              name: "idx_corvid_coverage_confirmations_tenant_created"

    add_check_constraint :corvid_coverage_confirmations,
      "answer IN (#{ANSWERS.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_coverage_confirmations_answer_check"
    add_check_constraint :corvid_coverage_confirmations,
      "lookup_method IN (#{LOOKUP_METHODS.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_coverage_confirmations_lookup_method_check"
    add_check_constraint :corvid_coverage_confirmations,
      "btrim(requested_by_identifier) <> ''",
      name: "corvid_coverage_confirmations_requested_by_present_check"
    add_check_constraint :corvid_coverage_confirmations,
      "btrim(requesting_organization_identifier) <> ''",
      name: "corvid_coverage_confirmations_requesting_org_present_check"
    add_check_constraint :corvid_coverage_confirmations,
      "btrim(reason) <> ''",
      name: "corvid_coverage_confirmations_reason_present_check"
    add_check_constraint :corvid_coverage_confirmations,
      "service_code IS NULL OR btrim(service_code) <> ''",
      name: "corvid_coverage_confirmations_service_code_present_check"
  end
end
