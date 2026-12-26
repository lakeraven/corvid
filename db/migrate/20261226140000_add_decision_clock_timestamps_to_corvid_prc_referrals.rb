# frozen_string_literal: true

# corvid#1238: record when a PRC referral was submitted and when it was
# authorized, denied, or deferred. Both columns are nullable: a missing
# timestamp means the system cannot tell, never that the event did not
# happen. Existing rows are left null (no backfill).
class AddDecisionClockTimestampsToCorvidPrcReferrals < ActiveRecord::Migration[8.1]
  def change
    add_column :corvid_prc_referrals, :submitted_at, :datetime
    add_column :corvid_prc_referrals, :decided_at, :datetime
  end
end
