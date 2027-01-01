# frozen_string_literal: true

# corvid#332 (slice 1): one row per recorded life outcome for a case in a
# program (housed, returned to homelessness, ...). Codes only: the program,
# the outcome code from that program's vocabulary in ProgramRegistry, the
# day of the outcome, who recorded it, and where it came from. No free-text
# column, so no new PHI surface. Rows are append-only. An outcome is
# recorded, never inferred: no row means the outcome is unknown. Recording
# an outcome never changes the case or its enrollments.
#
# The vocabulary is per program and lives in ProgramRegistry, so the
# database checks only that the codes are present; the model checks them
# against the vocabulary and the case's enrollment. outcome_on cannot
# precede 2000-01-01 (the model also refuses a day after today).
class CreateCorvidCaseOutcomes < ActiveRecord::Migration[8.1]
  SOURCES = %w[staff_entry outcome_event].freeze

  def change
    create_table :corvid_case_outcomes do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :case, null: false,
                   foreign_key: { to_table: :corvid_cases }
      t.string :program_code, null: false
      t.string :outcome_code, null: false
      t.date :outcome_on, null: false
      t.string :recorded_by_identifier, null: false
      t.string :source, null: false

      t.timestamps
    end

    add_index :corvid_case_outcomes,
              [ :tenant_identifier, :case_id, :outcome_on ],
              name: "idx_corvid_case_outcomes_tenant_case_outcome_on"

    add_check_constraint :corvid_case_outcomes,
      "source IN (#{SOURCES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_case_outcomes_source_check"
    add_check_constraint :corvid_case_outcomes,
      "btrim(program_code) <> ''",
      name: "corvid_case_outcomes_program_code_present_check"
    add_check_constraint :corvid_case_outcomes,
      "btrim(outcome_code) <> ''",
      name: "corvid_case_outcomes_outcome_code_present_check"
    add_check_constraint :corvid_case_outcomes,
      "btrim(recorded_by_identifier) <> ''",
      name: "corvid_case_outcomes_recorded_by_present_check"
    add_check_constraint :corvid_case_outcomes,
      "outcome_on >= DATE '2000-01-01'",
      name: "corvid_case_outcomes_outcome_on_check"
  end
end
