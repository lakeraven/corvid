# frozen_string_literal: true

# corvid#1241: record the automatic medical priority and a reviewer, time,
# reviewed priority, and vault token for the rationale. All columns are
# nullable: a missing review means authorization cannot proceed, never that
# a review happened. Existing rows are left null (no backfill).
class AddPriorityReviewToCorvidPrcReferrals < ActiveRecord::Migration[8.1]
  def change
    add_column :corvid_prc_referrals, :automatic_medical_priority, :integer
    add_column :corvid_prc_referrals, :reviewed_medical_priority, :integer
    add_column :corvid_prc_referrals, :priority_reviewed_by_identifier, :string
    add_column :corvid_prc_referrals, :priority_reviewed_at, :datetime
    add_column :corvid_prc_referrals, :priority_review_rationale_token, :string
  end
end
