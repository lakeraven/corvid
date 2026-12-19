# frozen_string_literal: true

# corvid#328, review thread: a decision for a past as_of must use only what
# was recorded by that as_of. created_at says when a policy was recorded,
# but expires_on can be set later, and backdated, so without knowing when
# it was set a later retirement would change the outcome of an earlier
# evaluation on replay. expires_on_recorded_at is when expires_on was
# recorded: equal to created_at when the policy was created with an
# expiry, else the moment expires_on was set from null. A policy is in
# force on a date as of a moment when it was created by that moment,
# effective_on <= date, and expires_on is null, >= date, or was recorded
# after that moment. The model alone writes the column.
#
# The CHECKs keep the pair together (an expiry is never present without
# the moment it was recorded, which would otherwise let a backdated expiry
# act on every past as_of) and keep the recorded moment no earlier than
# the row itself.
class AddExpiresOnRecordedAtToCorvidAlternateResourcePolicies < ActiveRecord::Migration[8.1]
  def change
    add_column :corvid_alternate_resource_policies, :expires_on_recorded_at, :datetime

    add_check_constraint :corvid_alternate_resource_policies,
      "(expires_on IS NULL AND expires_on_recorded_at IS NULL) OR " \
      "(expires_on IS NOT NULL AND expires_on_recorded_at IS NOT NULL)",
      name: "corvid_ar_policies_expires_on_recorded_pair_check"
    add_check_constraint :corvid_alternate_resource_policies,
      "expires_on_recorded_at IS NULL OR expires_on_recorded_at >= created_at",
      name: "corvid_ar_policies_expires_on_recorded_at_check"
  end
end
