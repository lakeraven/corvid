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
  # Same set as CoverageConfirmation::REASONS.
  REASONS = %w[
    authorized in_review denied deferred
    incomplete_request no_record ambiguous_match lookup_failed
    no_matching_service contradictory incomplete_authorization not_in_review
  ].freeze
  IDENTIFIER_PATTERN = "^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$"
  SERVICE_CODE_PATTERN = "^[A-Z0-9][A-Z0-9.-]{0,15}$"
  # Same range as CoverageConfirmation::USABLE_DATES.
  FIRST_USABLE_DATE = "1900-01-01"
  LAST_USABLE_DATE = "2199-12-31"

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
    # Identifiers and codes only, so no free text (a patient name, say)
    # can reach this append-only row through a bulk write either. Same
    # shapes as CoverageConfirmation::IDENTIFIER_FORMAT and
    # SERVICE_CODE_FORMAT; each also refuses blank.
    add_check_constraint :corvid_coverage_confirmations,
      "requested_by_identifier ~ '#{IDENTIFIER_PATTERN}'",
      name: "corvid_coverage_confirmations_requested_by_shape_check"
    add_check_constraint :corvid_coverage_confirmations,
      "requesting_organization_identifier ~ '#{IDENTIFIER_PATTERN}'",
      name: "corvid_coverage_confirmations_requesting_org_shape_check"
    add_check_constraint :corvid_coverage_confirmations,
      "reason IN (#{REASONS.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_coverage_confirmations_reason_check"
    add_check_constraint :corvid_coverage_confirmations,
      "service_code IS NULL OR service_code ~ '#{SERVICE_CODE_PATTERN}'",
      name: "corvid_coverage_confirmations_service_code_shape_check"
    add_check_constraint :corvid_coverage_confirmations,
      "service_date IS NULL OR (service_date >= '#{FIRST_USABLE_DATE}' AND service_date <= '#{LAST_USABLE_DATE}')",
      name: "corvid_coverage_confirmations_service_date_range_check"
  end
end
