# frozen_string_literal: true

module Corvid
  # Sends one committed PRC referral status to the EHR.
  #
  # Idempotency key: "prc_referral:<id>:chs_status:<target_status>"
  # (ReferralStatusSync.idempotency_key_for). One outbox row per referral
  # and terminal status. A second delivery locks that row and returns
  # without a remote call unless the row is still pending.
  #
  # Retry policy: the row's attempts count is the only budget
  # (MAX_ATTEMPTS). Every remote call increments attempts, and that write
  # is saved before a retry is enqueued. Exactly true marks the row
  # synced. AdapterError::Permanent and NotImplementedError dead-letter
  # on that attempt. A transient error, any other StandardError, or a
  # result other than true records last_error_class and re-enqueues with
  # a growing wait of 2**attempts seconds while attempts < MAX_ATTEMPTS,
  # then dead-letters. The job does not raise for those outcomes. A
  # missing or non-true result is never treated as synced. Logs carry
  # class names and ids only, never exception messages.
  class ReferralStatusSyncJob < ::ActiveJob::Base
    MAX_ATTEMPTS = 5

    # A remote result other than exactly true. Named so last_error_class
    # can record it without treating the call as synced.
    class UnconfirmedResult < StandardError; end

    def perform(sync_id, tenant_identifier)
      Corvid::TenantContext.with_tenant(tenant_identifier) do
        sync = ReferralStatusSync.find_by(id: sync_id)
        return if sync.nil?

        retry_later = false
        sync.with_lock { retry_later = handle_locked(sync) }
        reenqueue(sync) if retry_later
      end
    end

    private

    def handle_locked(sync)
      return false unless sync.state == "pending"
      return supersede(sync) if status_drifted?(sync)

      deliver(sync)
    end

    def status_drifted?(sync)
      sync.prc_referral.status.to_s != sync.target_status.to_s
    end

    def supersede(sync)
      sync.update!(state: "superseded")
      false
    end

    def deliver(sync)
      result = remote_result(sync)
      record_attempt(sync)
      finish_attempt(sync, result)
    end

    def remote_result(sync)
      remote_update(sync)
    rescue StandardError, NotImplementedError => error
      error
    end

    def remote_update(sync)
      Corvid.adapter.update_referral(
        sync.referral_identifier,
        chs_approval_status: sync.chs_approval_status
      )
    end

    def record_attempt(sync)
      sync.attempts += 1
    end

    def finish_attempt(sync, result)
      if result == true
        mark_synced(sync)
      elsif terminal_failure?(result)
        dead_letter(sync, result)
      elsif result.is_a?(StandardError)
        retry_or_dead_letter(sync, result)
      else
        retry_or_dead_letter(sync, UnconfirmedResult)
      end
    end

    def terminal_failure?(result)
      result.is_a?(AdapterError::Permanent) || result.is_a?(NotImplementedError)
    end

    def mark_synced(sync)
      sync.update!(state: "synced", synced_at: Time.current)
      false
    end

    def retry_or_dead_letter(sync, error)
      sync.last_error_class = error_name(error)
      if sync.attempts < MAX_ATTEMPTS
        sync.save!
        log_failure(sync, error)
        true
      else
        dead_letter(sync, error)
      end
    end

    def dead_letter(sync, error)
      sync.update!(
        state: "dead_lettered",
        dead_lettered_at: Time.current,
        last_error_class: error_name(error)
      )
      log_failure(sync, error)
      false
    end

    def reenqueue(sync)
      retry_job(wait: 2**sync.attempts)
    end

    def log_failure(sync, error)
      Rails.logger.warn(
        "ReferralStatusSyncJob id=#{sync.id} attempts=#{sync.attempts} " \
        "error_class=#{error_name(error)}"
      )
    end

    def error_name(error)
      error.is_a?(Module) ? error.name : error.class.name
    end
  end
end
