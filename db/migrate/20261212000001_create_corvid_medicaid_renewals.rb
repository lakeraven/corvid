# frozen_string_literal: true

# corvid#410: one row per recorded Medicaid renewal or redetermination date
# for a member. Codes only (source, the day the fact was known, and an
# optional due date). A null renewal_due_on means the date is unknown,
# never that the member is not due. Rows are append-only; a later fact is
# a new row. The current fact for a member is the latest as_of_on, and
# the highest id when two rows share that day.
#
# as_of_on cannot precede 2000-01-01. renewal_due_on, when present, has
# the same floor and cannot be more than two years after as_of_on. The
# cast to date matches Ruby `as_of + 2.years`, including 29 February,
# which both clamp to the 28th in a common year. A null
# facility_identifier means the member is not assigned to a facility;
# a blank value is rejected.
class CreateCorvidMedicaidRenewals < ActiveRecord::Migration[8.1]
  SOURCES = %w[eligibility_response state_case_data staff_entry].freeze

  AS_OF_ON_CHECK = "as_of_on >= DATE '2000-01-01'"
  RENEWAL_DUE_ON_CHECK = <<~SQL.squish
    renewal_due_on IS NULL OR (
      renewal_due_on >= DATE '2000-01-01' AND
      renewal_due_on <= (as_of_on + INTERVAL '2 years')::date
    )
  SQL
  FACILITY_IDENTIFIER_CHECK = "facility_identifier IS NULL OR btrim(facility_identifier) <> ''"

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
    add_check_constraint :corvid_medicaid_renewals,
      AS_OF_ON_CHECK,
      name: "corvid_medicaid_renewals_as_of_on_check"
    add_check_constraint :corvid_medicaid_renewals,
      RENEWAL_DUE_ON_CHECK,
      name: "corvid_medicaid_renewals_renewal_due_on_check"
    add_check_constraint :corvid_medicaid_renewals,
      FACILITY_IDENTIFIER_CHECK,
      name: "corvid_medicaid_renewals_facility_identifier_present_check"
  end
end
