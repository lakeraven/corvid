# frozen_string_literal: true

# corvid#122: CSC and 105(l) lease cost entries. Track and report only.
# Amounts are integer cents; a null amount means the figure is unknown.
# Nothing in this table computes a reimbursement, an indirect-cost rate,
# a CSC or 105(l) formula, or a proration.
class CreateCorvidIsdeaaCostEntries < ActiveRecord::Migration[8.1]
  COST_TYPES = %w[csc lease_105l].freeze

  AMOUNT_CHECK = "amount_cents IS NULL OR amount_cents >= 0"
  PERIOD_CHECK = "period_end >= period_start"
  RECORDED_BY_CHECK = "btrim(recorded_by_identifier) <> ''"
  SOURCE_NOTE_CHECK = "btrim(source_note) <> ''"
  CSC_PROGRAM_CHECK = "cost_type <> 'csc' OR (program_identifier IS NOT NULL AND btrim(program_identifier) <> '')"
  LEASE_FACILITY_CHECK = "cost_type <> 'lease_105l' OR (facility_identifier IS NOT NULL AND btrim(facility_identifier) <> '')"

  def change
    create_cost_entries_table
    add_cost_entry_indexes
    add_correction_foreign_key
    add_cost_entry_checks
  end

  private

  def create_cost_entries_table
    create_table :corvid_isdeaa_cost_entries do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :program_identifier
      t.string :cost_type, null: false
      t.date :period_start, null: false
      t.date :period_end, null: false
      t.bigint :amount_cents
      t.string :source_note, null: false
      t.string :recorded_by_identifier, null: false
      t.references :corrects_entry, index: { unique: true }

      t.timestamps
    end
  end

  def add_cost_entry_indexes
    add_index :corvid_isdeaa_cost_entries,
              [ :tenant_identifier, :cost_type, :period_start ],
              name: "idx_corvid_isdeaa_costs_tenant_type_period"
    add_index :corvid_isdeaa_cost_entries,
              [ :tenant_identifier, :cost_type, :id ],
              unique: true,
              name: "idx_corvid_isdeaa_costs_tenant_type_id"
  end

  # MATCH SIMPLE is PostgreSQL's default, so a NULL corrects_entry_id skips
  # the check. A present id must match tenant_identifier and cost_type.
  def add_correction_foreign_key
    add_foreign_key :corvid_isdeaa_cost_entries,
                    :corvid_isdeaa_cost_entries,
                    column: [ :tenant_identifier, :cost_type, :corrects_entry_id ],
                    primary_key: [ :tenant_identifier, :cost_type, :id ],
                    name: "fk_corvid_isdeaa_costs_same_tenant_type"
  end

  def add_cost_entry_checks
    add_type_and_amount_checks
    add_period_and_text_checks
    add_subject_checks
  end

  def add_type_and_amount_checks
    add_check_constraint :corvid_isdeaa_cost_entries,
      in_list("cost_type", COST_TYPES),
      name: "corvid_isdeaa_cost_entries_cost_type_check"
    add_check_constraint :corvid_isdeaa_cost_entries,
      AMOUNT_CHECK,
      name: "corvid_isdeaa_cost_entries_amount_cents_check"
  end

  def add_period_and_text_checks
    add_check_constraint :corvid_isdeaa_cost_entries,
      PERIOD_CHECK,
      name: "corvid_isdeaa_cost_entries_period_order_check"
    add_check_constraint :corvid_isdeaa_cost_entries,
      RECORDED_BY_CHECK,
      name: "corvid_isdeaa_cost_entries_recorded_by_check"
    add_check_constraint :corvid_isdeaa_cost_entries,
      SOURCE_NOTE_CHECK,
      name: "corvid_isdeaa_cost_entries_source_note_check"
  end

  def add_subject_checks
    add_check_constraint :corvid_isdeaa_cost_entries,
      CSC_PROGRAM_CHECK,
      name: "corvid_isdeaa_cost_entries_csc_program_check"
    add_check_constraint :corvid_isdeaa_cost_entries,
      LEASE_FACILITY_CHECK,
      name: "corvid_isdeaa_cost_entries_lease_facility_check"
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end
end
