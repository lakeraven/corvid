# frozen_string_literal: true

module Corvid
  # Sends the provider notice for one authorized referral. Missing or no
  # longer authorized referrals return without a send.
  class ReferralDeliveryJob < ::ActiveJob::Base
    def perform(tenant, referral_id)
      Corvid::TenantContext.with_tenant(tenant) do
        referral = PrcReferral.find_by(id: referral_id)
        return if referral.nil?
        return unless referral.status.to_s == "authorized"

        ReferralDeliveryPort.deliver!(referral)
      end
    end
  end
end
