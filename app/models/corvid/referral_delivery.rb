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

    # Durable enqueue_failed row. A pending delivery is failed in place so
    # a later retry enqueue cannot leave the pending lock in force.
    # Recording failure is logged by class name and never raised.
    def self.record_enqueue_failure!(referral:, tenant:, delivery: nil)
      Corvid::TenantContext.with_tenant(tenant) do
        persist_enqueue_failure!(referral, delivery)
      end
    rescue StandardError, NotImplementedError => error
      Rails.logger.warn(
        "ReferralDelivery enqueue failure record failed error_class=#{error.class.name}"
      )
    end

    def self.persist_enqueue_failure!(referral, delivery)
      if delivery&.status.to_s == "pending"
        fail_pending_enqueue!(delivery)
      else
        create_enqueue_failed!(referral)
      end
    end

    def self.fail_pending_enqueue!(delivery)
      now = Time.current
      where(id: delivery.id, status: "pending").update_all(
        status: "failed", failure_code: "enqueue_failed", updated_at: now
      )
    end

    def self.create_enqueue_failed!(referral)
      create!(
        prc_referral: referral,
        facility_identifier: referral.facility_identifier,
        channel: "email",
        status: "failed",
        failure_code: "enqueue_failed"
      )
    end

    private_class_method :persist_enqueue_failure!, :fail_pending_enqueue!,
      :create_enqueue_failed!
  end
end
