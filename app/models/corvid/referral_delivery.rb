# frozen_string_literal: true

module Corvid
  # One provider-notice delivery attempt for a PRC referral (corvid#1275).
  # token_digest and recipient_digest hold SHA-256 hex only.
  class ReferralDelivery < Corvid::ApplicationRecord
    self.table_name = "corvid_referral_deliveries"

    include TenantScoped

    CHANNELS = %w[email].freeze
    STATUSES = %w[pending sent failed bounced].freeze
    FAILURE_CODES = %w[
      no_contact invalid_contact contact_lookup_failed invalid_configuration
      invalid_link unsafe_reference deliveries_disabled send_error interrupted
      enqueue_failed
    ].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
  end
end
