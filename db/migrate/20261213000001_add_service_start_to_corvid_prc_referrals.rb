# frozen_string_literal: true

# Issue #503: the instant the emergency care began. Lateness of an emergency
# notification is notification_date - service_start (42 CFR 136.24), so a
# referral notified in time is not late because it was worked later. Nullable:
# existing referrals have no recorded service start, and a missing value
# cannot be determined and routes to exception review.
class AddServiceStartToCorvidPrcReferrals < ActiveRecord::Migration[8.1]
  def change
    add_column :corvid_prc_referrals, :service_start, :datetime
  end
end
