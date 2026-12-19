# frozen_string_literal: true

# corvid#328, owner decision 4: an as_of at or after the database's current
# time cannot be placed (policies recorded at or before it could still
# arrive), so the evaluator records could_not_determine with reason
# as_of_not_placeable. No policy resolved for it, so the CHECK accepts that
# reason only on a row that names no policy.
class AddAsOfNotPlaceableToCorvidArPolicyAppsReason < ActiveRecord::Migration[8.1]
  TABLE = :corvid_alternate_resource_policy_applications
  NAME = "corvid_ar_policy_apps_reason_check"
  PRIOR_REASONS = %w[no_policy_in_force ambiguous_policy unverified_resources].freeze

  OLD_REASON_CHECK = <<~SQL.squish
    (outcome <> 'could_not_determine' AND reason IS NULL) OR
    (outcome = 'could_not_determine' AND reason IS NOT NULL AND reason IN (#{PRIOR_REASONS.map { |code| "'#{code}'" }.join(",")}))
  SQL
  NEW_REASON_CHECK = <<~SQL.squish
    (outcome <> 'could_not_determine' AND reason IS NULL) OR
    (outcome = 'could_not_determine' AND reason IS NOT NULL AND reason IN (#{PRIOR_REASONS.map { |code| "'#{code}'" }.join(",")})) OR
    (outcome = 'could_not_determine' AND reason IS NOT NULL AND reason = 'as_of_not_placeable' AND alternate_resource_policy_id IS NULL)
  SQL

  def up
    remove_check_constraint TABLE, name: NAME
    add_check_constraint TABLE, NEW_REASON_CHECK, name: NAME
  end

  # Fails if an as_of_not_placeable row exists, rather than dropping it.
  def down
    remove_check_constraint TABLE, name: NAME
    add_check_constraint TABLE, OLD_REASON_CHECK, name: NAME
  end
end
