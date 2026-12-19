# frozen_string_literal: true

# corvid#183: a configured, dated split of a program's paid amounts between
# the state and the local share, replacing the hard-coded 50/50 default.
# Shares are basis points (10000 = 100%), each 0..10000, and the two always
# sum to exactly 10000. The window [effective_on, effective_until] is
# inclusive at both ends and must not run backwards. A report that finds no
# rule, more than one rule, or a rule that does not cover its range reports
# the shares as undetermined; it never assumes a split.
class CreateCorvidProgramShareRules < ActiveRecord::Migration[8.1]
  def change
    create_table :corvid_program_share_rules do |t|
      t.string :tenant_identifier, null: false
      t.string :program_identifier, null: false
      t.integer :state_share_basis_points, null: false
      t.integer :local_share_basis_points, null: false
      t.date :effective_on, null: false
      t.date :effective_until, null: false

      t.timestamps
    end

    add_index :corvid_program_share_rules,
              [ :tenant_identifier, :program_identifier, :effective_on ],
              name: "idx_corvid_program_share_rules_tenant_program_effective"

    add_check_constraint :corvid_program_share_rules,
      "state_share_basis_points BETWEEN 0 AND 10000",
      name: "corvid_program_share_rules_state_basis_points_check"
    add_check_constraint :corvid_program_share_rules,
      "local_share_basis_points BETWEEN 0 AND 10000",
      name: "corvid_program_share_rules_local_basis_points_check"
    add_check_constraint :corvid_program_share_rules,
      "state_share_basis_points + local_share_basis_points = 10000",
      name: "corvid_program_share_rules_basis_points_sum_check"
    add_check_constraint :corvid_program_share_rules,
      "effective_until >= effective_on",
      name: "corvid_program_share_rules_effective_window_check"
    add_check_constraint :corvid_program_share_rules,
      "btrim(tenant_identifier) <> ''",
      name: "corvid_program_share_rules_tenant_identifier_present_check"
    add_check_constraint :corvid_program_share_rules,
      "btrim(program_identifier) <> ''",
      name: "corvid_program_share_rules_program_identifier_present_check"
  end
end
