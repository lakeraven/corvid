# frozen_string_literal: true

# Issue #926: positive evidence that a patient is eligible for a resource
# they are not enrolled in. The source, the date the source says
# eligibility held, and when Corvid recorded it are stored together or not
# at all. "inferred" is not evidence, so it is not an accepted source.
class AddEligibilityEvidenceToCorvidAlternateResourceChecks < ActiveRecord::Migration[8.1]
  SOURCES = %w[eligibility_response state_case_data registration staff_entry].freeze
  COMPLETE_CHECK_NAME = "corvid_arc_eligibility_evidence_complete_check"
  SOURCE_CHECK_NAME = "corvid_arc_eligibility_evidence_source_check"

  def up
    add_column :corvid_alternate_resource_checks, :eligibility_evidence_source, :string
    add_column :corvid_alternate_resource_checks, :eligibility_evidence_as_of, :date
    add_column :corvid_alternate_resource_checks, :eligibility_evidence_recorded_at, :datetime
    add_check_constraint :corvid_alternate_resource_checks, complete_sql, name: COMPLETE_CHECK_NAME
    add_check_constraint :corvid_alternate_resource_checks, source_sql, name: SOURCE_CHECK_NAME
  end

  def down
    remove_check_constraint :corvid_alternate_resource_checks, name: SOURCE_CHECK_NAME
    remove_check_constraint :corvid_alternate_resource_checks, name: COMPLETE_CHECK_NAME
    remove_column :corvid_alternate_resource_checks, :eligibility_evidence_recorded_at
    remove_column :corvid_alternate_resource_checks, :eligibility_evidence_as_of
    remove_column :corvid_alternate_resource_checks, :eligibility_evidence_source
  end

  private

  def complete_sql
    "(eligibility_evidence_source IS NULL AND eligibility_evidence_as_of IS NULL " \
      "AND eligibility_evidence_recorded_at IS NULL) OR " \
      "(eligibility_evidence_source IS NOT NULL AND eligibility_evidence_as_of IS NOT NULL " \
      "AND eligibility_evidence_recorded_at IS NOT NULL)"
  end

  def source_sql
    "eligibility_evidence_source IS NULL OR eligibility_evidence_source IN (#{quoted(SOURCES)})"
  end

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(",")
  end
end
