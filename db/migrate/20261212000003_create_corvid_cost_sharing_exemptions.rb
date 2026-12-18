# frozen_string_literal: true

# corvid#439: one row per recorded AI/AN cost-sharing exemption finding for a
# person. A row says that staff, from the evidence it references, recorded
# the person as exempt or not_exempt for an effective period (effective_on
# through effective_through, both inclusive; a null effective_through is
# open-ended only when effective_through_open_ended is true, and the
# database refuses a null end without that marker on every write path,
# bulk SQL included). It records a staff finding from evidence; it does not decide
# who qualifies.
#
# "unknown" is never stored. It is the absence of a row effective on the day
# asked about, never a not_exempt finding. Rows are append-only; a later
# finding is a new row. Among the rows effective on a day, the one entered
# last (highest id) wins; recorded_at is informational.
class CreateCorvidCostSharingExemptions < ActiveRecord::Migration[8.1]
  STATUSES = %w[exempt not_exempt].freeze

  def change
    create_table :corvid_cost_sharing_exemptions do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :person_identifier, null: false
      t.string :status, null: false
      t.date :effective_on, null: false
      t.date :effective_through
      # True exactly when effective_through is null: an explicit open end.
      # The model sets it from an explicit nil only, never from a value that
      # failed to parse.
      t.boolean :effective_through_open_ended, null: false, default: false
      t.string :evidence_reference, null: false
      t.string :recorded_by_identifier, null: false
      t.datetime :recorded_at, null: false

      t.timestamps
    end

    add_index :corvid_cost_sharing_exemptions,
              [ :tenant_identifier, :person_identifier, :effective_on ],
              name: "idx_corvid_cost_sharing_exemptions_tenant_person_effective"

    add_check_constraint :corvid_cost_sharing_exemptions,
      "status IN (#{STATUSES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_cost_sharing_exemptions_status_check"
    add_check_constraint :corvid_cost_sharing_exemptions,
      "effective_through IS NULL OR effective_through >= effective_on",
      name: "corvid_cost_sharing_exemptions_effective_period_check"
    # A null end is open-ended only when marked so; a marked end is null.
    add_check_constraint :corvid_cost_sharing_exemptions,
      "(effective_through IS NULL) = effective_through_open_ended",
      name: "corvid_cost_sharing_exemptions_open_ended_check"
    add_check_constraint :corvid_cost_sharing_exemptions,
      "evidence_reference ~ '[A-Za-z0-9]'",
      name: "corvid_cost_sharing_exemptions_evidence_reference_check"
    add_check_constraint :corvid_cost_sharing_exemptions,
      "btrim(tenant_identifier) <> ''",
      name: "corvid_cost_sharing_exemptions_tenant_identifier_check"
    add_check_constraint :corvid_cost_sharing_exemptions,
      "btrim(person_identifier) <> ''",
      name: "corvid_cost_sharing_exemptions_person_identifier_check"
    add_check_constraint :corvid_cost_sharing_exemptions,
      "btrim(recorded_by_identifier) <> ''",
      name: "corvid_cost_sharing_exemptions_recorded_by_identifier_check"
    # Effective dates are real days, never +/-infinity.
    add_check_constraint :corvid_cost_sharing_exemptions,
      "isfinite(effective_on)",
      name: "corvid_cost_sharing_exemptions_effective_on_finite_check"
    add_check_constraint :corvid_cost_sharing_exemptions,
      "effective_through IS NULL OR isfinite(effective_through)",
      name: "corvid_cost_sharing_exemptions_effective_through_finite_check"
    # Not infinity, and not before the system could have recorded anything.
    add_check_constraint :corvid_cost_sharing_exemptions,
      "isfinite(recorded_at) AND recorded_at >= '2000-01-01'",
      name: "corvid_cost_sharing_exemptions_recorded_at_check"
  end
end
