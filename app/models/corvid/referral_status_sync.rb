# frozen_string_literal: true

module Corvid
  # One durable EHR status sync for a PRC referral. The committed
  # transition finds or creates the row; ReferralStatusSyncJob sends it.
  #
  # The idempotency key is prc_referral:<id>:chs_status:<target_status>.
  # The unique index is the only guard. A uniqueness validation would add
  # a racy query before the insert, so this model does not declare one.
  class ReferralStatusSync < Corvid::ApplicationRecord
    self.table_name = "corvid_referral_status_syncs"

    include TenantScoped

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    def self.idempotency_key_for(referral, target_status)
      "prc_referral:#{referral.id}:chs_status:#{target_status}"
    end
  end
end
