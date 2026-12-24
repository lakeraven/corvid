# frozen_string_literal: true

# corvid#329 (slice 1): one row per after-hours intake, the structured
# voicemail a caller leaves outside clinic hours. Every PHI value the caller
# gives (patient name, date of birth, vendor, callback number, nature of the
# emergency) is held only as a vault token (ADR 0003); the row itself carries
# identifiers, the received time and the date of service. Every column but
# facility_identifier is required, and the check constraints refuse a blank
# or whitespace-only intake identifier or token, so nothing is defaulted and
# a missing value can never be stored as an empty string.
class CreateCorvidAfterHoursIntakes < ActiveRecord::Migration[8.1]
  TOKEN_COLUMNS = %i[
    patient_name_token date_of_birth_token vendor_token callback_number_token emergency_nature_token
  ].freeze

  def change
    create_table :corvid_after_hours_intakes do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :intake_identifier, null: false
      t.datetime :received_at, null: false
      t.date :service_date, null: false
      TOKEN_COLUMNS.each { |column| t.string column, null: false }

      t.timestamps
    end

    add_index :corvid_after_hours_intakes, :intake_identifier, unique: true,
              name: "idx_corvid_after_hours_intakes_intake_identifier"
    add_index :corvid_after_hours_intakes, [ :tenant_identifier, :received_at ],
              name: "idx_corvid_after_hours_intakes_tenant_received_at"
    add_index :corvid_after_hours_intakes, [ :tenant_identifier, :facility_identifier, :received_at ],
              name: "idx_corvid_after_hours_intakes_tenant_facility_received_at"

    add_check_constraint :corvid_after_hours_intakes,
      "btrim(intake_identifier) <> ''",
      name: "corvid_after_hours_intakes_intake_identifier_present_check"
    TOKEN_COLUMNS.each do |column|
      add_check_constraint :corvid_after_hours_intakes,
        "btrim(#{column}) <> ''",
        name: "corvid_after_hours_intakes_#{column}_present_check"
    end
  end
end
