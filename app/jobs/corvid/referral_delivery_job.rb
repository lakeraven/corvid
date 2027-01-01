# frozen_string_literal: true

module Corvid
  # Sends the provider notice for one authorized referral. Missing or no
  # longer authorized referrals return without a send.
  #
  # A young pending delivery is retried after 16 minutes, longer than the
  # port's stale window. send_error and contact_lookup_failed retry with
  # backoff. At most five executions; giving up logs class, ids, and code.
  class ReferralDeliveryJob < ::ActiveJob::Base
    MAX_EXECUTIONS = 5
    PENDING_WAIT = 16.minutes
    FAILURE_WAITS = [ 1.minute, 5.minutes, 15.minutes, 60.minutes ].freeze
    RETRYABLE_FAILURES = %w[send_error contact_lookup_failed].freeze

    def perform(tenant, referral_id)
      delivery = deliver_if_authorized(tenant, referral_id)
      retry_or_give_up(tenant, referral_id, delivery)
    end

    private

    def deliver_if_authorized(tenant, referral_id)
      Corvid::TenantContext.with_tenant(tenant) do
        referral = PrcReferral.find_by(id: referral_id)
        next if referral.nil?
        next unless referral.status.to_s == "authorized"

        ReferralDeliveryPort.deliver!(referral)
      end
    end

    def retry_or_give_up(tenant, referral_id, delivery)
      wait, code = retry_wait_and_code(delivery)
      return if wait.nil?

      if executions >= MAX_EXECUTIONS
        log_give_up(tenant, referral_id, delivery, code)
      else
        retry_or_record_enqueue_failure(tenant, referral_id, delivery, wait, code)
      end
    end

    def retry_or_record_enqueue_failure(tenant, referral_id, delivery, wait, code)
      retried = retry_job(wait: wait)
      return if retried

      record_retry_enqueue_failure(tenant, referral_id, delivery, code, enqueue_error)
    rescue StandardError, NotImplementedError => error
      record_retry_enqueue_failure(tenant, referral_id, delivery, code, error)
    end

    def record_retry_enqueue_failure(tenant, referral_id, delivery, code, error)
      log_retry_enqueue_failure(tenant, referral_id, delivery, code, error)
      referral = nil
      Corvid::TenantContext.with_tenant(tenant) do
        referral = PrcReferral.find_by(id: referral_id)
      end
      return if referral.nil?

      ReferralDelivery.record_enqueue_failure!(
        referral: referral, tenant: tenant, delivery: delivery
      )
    end

    def log_retry_enqueue_failure(tenant, referral_id, delivery, code, error)
      error_class = error ? error.class.name : ActiveJob::EnqueueError.name
      Rails.logger.warn(
        "#{self.class.name} retry_enqueue_failed error_class=#{error_class} " \
        "tenant=#{tenant} referral_id=#{referral_id} delivery_id=#{delivery&.id} code=#{code}"
      )
    end

    def retry_wait_and_code(delivery)
      return [ nil, nil ] if delivery.nil?

      if delivery.status.to_s == "pending"
        [ PENDING_WAIT, "pending" ]
      elsif retryable_failure?(delivery)
        [ failure_wait, delivery.failure_code ]
      else
        [ nil, nil ]
      end
    end

    def retryable_failure?(delivery)
      delivery.status.to_s == "failed" &&
        RETRYABLE_FAILURES.include?(delivery.failure_code.to_s)
    end

    def failure_wait
      FAILURE_WAITS[executions - 1] || FAILURE_WAITS.last
    end

    def log_give_up(tenant, referral_id, delivery, code)
      Rails.logger.warn(
        "#{self.class.name} giving_up tenant=#{tenant} referral_id=#{referral_id} " \
        "delivery_id=#{delivery&.id} code=#{code}"
      )
    end
  end
end
