# frozen_string_literal: true

# corvid#328, first slice: a per-tenant, versioned alternate-resource
# policy registry. One rule type, payer_of_last_resort: every resource
# type must be unavailable and current for the date of service. A policy
# is in force on a date when effective_on <= date and expires_on is null
# or >= date. A row is never edited except to set expires_on once; a new
# rule is a new version. The same policy_key and version may exist in two
# tenants, never twice in one. lock_version gives optimistic locking so
# two writers cannot both set expires_on.
class CreateCorvidAlternateResourcePolicies < ActiveRecord::Migration[8.1]
  RULE_TYPES = %w[payer_of_last_resort].freeze

  def change
    create_table :corvid_alternate_resource_policies do |t|
      t.string :tenant_identifier, null: false
      t.string :policy_key, null: false
      t.integer :version, null: false
      t.string :rule_type, null: false
      t.date :effective_on, null: false
      t.date :expires_on
      t.integer :lock_version, null: false, default: 0

      t.timestamps
    end

    add_index :corvid_alternate_resource_policies,
              [ :tenant_identifier, :policy_key, :version ],
              unique: true,
              name: "idx_corvid_ar_policies_tenant_key_version"

    add_check_constraint :corvid_alternate_resource_policies,
      "rule_type IN (#{RULE_TYPES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_ar_policies_rule_type_check"
    add_check_constraint :corvid_alternate_resource_policies,
      "version > 0",
      name: "corvid_ar_policies_version_check"
    add_check_constraint :corvid_alternate_resource_policies,
      "expires_on IS NULL OR expires_on >= effective_on",
      name: "corvid_ar_policies_expires_on_check"
  end
end
