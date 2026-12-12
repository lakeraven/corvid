# frozen_string_literal: true

# corvid#410: one row per recorded Medicaid renewal or redetermination date
# for a member. Codes only (source, the day the fact was known, and an
# optional due date). A null renewal_due_on means the date is unknown,
# never that the member is not due. Rows are append-only; a later fact is
# a new row. The current fact for a member is the latest as_of_on, and
# the highest id when two rows share that day.
class CreateCorvidMedicaidRenewals < ActiveRecord::Migration[8.1]
  SOURCES = %w[eligibility_response state_case_data staff_entry].freeze

  def change
    create_table :corvid_medicaid_renewals do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :patient_identifier, null: false
      t.date :renewal_due_on
      t.string :source, null: false
      t.date :as_of_on, null: false

      t.timestamps
    end

    add_index :corvid_medicaid_renewals,
              [ :tenant_identifier, :patient_identifier, :as_of_on ],
              name: "idx_corvid_medicaid_renewals_tenant_patient_as_of"
    add_index :corvid_medicaid_renewals,
              [ :tenant_identifier, :renewal_due_on ],
              name: "idx_corvid_medicaid_renewals_tenant_renewal_due"

    add_check_constraint :corvid_medicaid_renewals,
      "source IN (#{SOURCES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_medicaid_renewals_source_check"
    add_check_constraint :corvid_medicaid_renewals,
      "btrim(patient_identifier) <> ''",
      name: "corvid_medicaid_renewals_patient_identifier_present_check"
  end
end
