# frozen_string_literal: true

# corvid#328, first slice: one append-only audit row per evaluation of a
# PRC referral against the tenant's alternate-resource policy. It records
# which policy version was applied (or none), which sources were checked
# and what was found, and the outcome. could_not_determine always carries
# the reason; a determined outcome never does, and is never stored
# without the policy that produced it. Codes only, no patient data.
class CreateCorvidAlternateResourcePolicyApplications < ActiveRecord::Migration[8.1]
  OUTCOMES = %w[no_alternate_resource alternate_resource_available could_not_determine].freeze
  REASONS = %w[no_policy_in_force ambiguous_policy unverified_resources].freeze
  RULE_TYPES = %w[payer_of_last_resort].freeze

  REASON_CHECK = <<~SQL.squish
    (outcome <> 'could_not_determine' AND reason IS NULL) OR
    (outcome = 'could_not_determine' AND reason IS NOT NULL AND reason IN (#{REASONS.map { |code| "'#{code}'" }.join(",")}))
  SQL
  POLICY_FIELDS_CHECK = <<~SQL.squish
    (alternate_resource_policy_id IS NULL AND policy_key IS NULL AND
     policy_version IS NULL AND rule_type IS NULL) OR
    (alternate_resource_policy_id IS NOT NULL AND policy_key IS NOT NULL AND
     policy_version IS NOT NULL AND rule_type IS NOT NULL)
  SQL
  DETERMINED_NEEDS_POLICY_CHECK =
    "outcome = 'could_not_determine' OR alternate_resource_policy_id IS NOT NULL"

  def change
    create_table :corvid_alternate_resource_policy_applications do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.bigint :prc_referral_id, null: false
      t.bigint :alternate_resource_policy_id
      t.bigint :determination_id
      t.string :policy_key
      t.integer :policy_version
      t.string :rule_type
      t.string :outcome, null: false
      t.string :reason
      t.date :date_of_service, null: false
      t.datetime :evaluated_at, null: false
      t.jsonb :sources, null: false

      t.timestamps
    end

    add_index :corvid_alternate_resource_policy_applications,
              [ :tenant_identifier, :prc_referral_id ],
              name: "idx_corvid_ar_policy_apps_tenant_referral"
    add_index :corvid_alternate_resource_policy_applications,
              :alternate_resource_policy_id,
              name: "idx_corvid_ar_policy_apps_policy"
    add_index :corvid_alternate_resource_policy_applications,
              :determination_id,
              name: "idx_corvid_ar_policy_apps_determination"

    add_foreign_key :corvid_alternate_resource_policy_applications, :corvid_prc_referrals,
      column: :prc_referral_id
    add_foreign_key :corvid_alternate_resource_policy_applications, :corvid_alternate_resource_policies,
      column: :alternate_resource_policy_id, on_delete: :restrict
    add_foreign_key :corvid_alternate_resource_policy_applications, :corvid_determinations,
      column: :determination_id

    add_check_constraint :corvid_alternate_resource_policy_applications,
      "outcome IN (#{OUTCOMES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_ar_policy_apps_outcome_check"
    add_check_constraint :corvid_alternate_resource_policy_applications,
      REASON_CHECK,
      name: "corvid_ar_policy_apps_reason_check"
    add_check_constraint :corvid_alternate_resource_policy_applications,
      POLICY_FIELDS_CHECK,
      name: "corvid_ar_policy_apps_policy_fields_check"
    add_check_constraint :corvid_alternate_resource_policy_applications,
      DETERMINED_NEEDS_POLICY_CHECK,
      name: "corvid_ar_policy_apps_determined_policy_check"
    add_check_constraint :corvid_alternate_resource_policy_applications,
      "rule_type IS NULL OR rule_type IN (#{RULE_TYPES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_ar_policy_apps_rule_type_check"
    add_check_constraint :corvid_alternate_resource_policy_applications,
      "policy_version IS NULL OR policy_version > 0",
      name: "corvid_ar_policy_apps_policy_version_check"
    add_check_constraint :corvid_alternate_resource_policy_applications,
      "jsonb_typeof(sources) = 'array'",
      name: "corvid_ar_policy_apps_sources_array_check"
  end
end
