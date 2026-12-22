# frozen_string_literal: true

# corvid#1215 (part of #916): channel-agnostic patient notification
# records emitted when a referral is submitted, approved, denied, or needs
# documents. One row per referral and kind (per documentation request for
# documentation_needed). No clinical text, patient name, or patient
# identifier is stored; the patient is reached through the referral.
class CreateCorvidPatientNotifications < ActiveRecord::Migration[8.1]
  KINDS = %w[referral_submitted referral_approved referral_denied documentation_needed].freeze
  DOCUMENT_TYPES = %w[
    proof_of_residency
    proof_of_tribal_affiliation
    alternate_resource_determination
    insurance_card
    income_verification
  ].freeze

  def change
    create_patient_notifications_table
    add_patient_notification_indexes
    add_check_constraint :corvid_patient_notifications,
      in_list("kind", KINDS),
      name: "corvid_patient_notifications_kind_check"
    add_check_constraint :corvid_patient_notifications,
      denial_fields_check,
      name: "corvid_patient_notifications_denial_fields_check"
    add_check_constraint :corvid_patient_notifications,
      documentation_fields_check,
      name: "corvid_patient_notifications_documentation_fields_check"
    add_check_constraint :corvid_patient_notifications,
      document_types_check,
      name: "corvid_patient_notifications_document_types_check"
  end

  private

  def create_patient_notifications_table
    create_table :corvid_patient_notifications do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
      t.string :kind, null: false
      t.string :referral_status, null: false
      t.text :next_steps, null: false
      t.string :explanation_token
      t.text :appeal_info
      t.string :documentation_request_identifier
      t.string :document_types, array: true, default: []
      t.string :idempotency_key, null: false

      t.timestamps
    end
  end

  def add_patient_notification_indexes
    add_index :corvid_patient_notifications, :idempotency_key,
              unique: true,
              name: "idx_corvid_patient_notifications_idempotency_key"
    add_index :corvid_patient_notifications, [ :tenant_identifier, :prc_referral_id ],
              name: "idx_corvid_patient_notifications_tenant_referral"
  end

  # A referral_denied row carries a non-blank explanation token and appeal
  # text; every other kind carries neither. NULL never satisfies the
  # "present" branch, so a missing token is refused.
  def denial_fields_check
    <<~SQL.squish
      (kind = 'referral_denied'
        AND COALESCE(btrim(explanation_token), '') <> ''
        AND COALESCE(btrim(appeal_info), '') <> '')
      OR (kind <> 'referral_denied'
        AND COALESCE(btrim(explanation_token), '') = ''
        AND COALESCE(btrim(appeal_info), '') = '')
    SQL
  end

  # A documentation_needed row carries a request identifier and at least
  # one document type; every other kind carries neither.
  def documentation_fields_check
    <<~SQL.squish
      (kind = 'documentation_needed'
        AND COALESCE(btrim(documentation_request_identifier), '') <> ''
        AND COALESCE(cardinality(document_types), 0) > 0)
      OR (kind <> 'documentation_needed'
        AND COALESCE(btrim(documentation_request_identifier), '') = ''
        AND COALESCE(cardinality(document_types), 0) = 0)
    SQL
  end

  # Every document type element is a known code and none is NULL. A NULL
  # column makes this check NULL, which passes; whether a kind needs any
  # document types is left to documentation_fields_check.
  def document_types_check
    quoted = DOCUMENT_TYPES.map { |value| connection.quote(value) }.join(",")
    <<~SQL.squish
      document_types <@ ARRAY[#{quoted}]::varchar[]
        AND array_position(document_types, NULL) IS NULL
    SQL
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end
end
