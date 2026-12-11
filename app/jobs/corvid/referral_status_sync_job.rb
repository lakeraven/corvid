# frozen_string_literal: true

module Corvid
  # Sends one committed PRC referral status to the EHR.
  #
  # Idempotency key: "prc_referral:<id>:chs_status:<target_status>"
  # (ReferralStatusSync.idempotency_key_for). One outbox row per referral
  # and terminal status.
  #
  # Exclusion is a session advisory lock on hashtextextended of
  # "corvid.referral_status_sync:<id>", taken with pg_try_advisory_lock
  # on one connection held for the whole perform. If that lock is not
  # acquired, the job logs "ReferralStatusSyncJob skipped_locked id=<id>"
  # at info (the id only) and returns without a remote call and without
  # changing the row. pg_advisory_unlock runs in ensure when the lock was
  # acquired. If the process dies, Postgres drops the session lock with
  # the connection. The row lock is not held across the remote call, and
  # that call runs with no open transaction. Around that call only,
  # current_facility_identifier is set to the row's facility_identifier
  # and the previous value is restored in ensure, including when the
  # adapter raises.
  #
  # Claim is a short transaction: lock the row, return when it is not
  # pending, dead-letter AttemptsExhausted when attempts is already at
  # least MAX_ATTEMPTS, dead-letter ReferralNotFound when the referral
  # is not visible under the row's tenant, supersede when its status
  # differs from target_status, otherwise increment attempts and commit.
  # The attempt is counted before the call. A crash during the call
  # leaves a pending row whose attempts includes that interrupted call.
  # A later delivery that finds the pending row already at MAX_ATTEMPTS
  # dead-letters it as AttemptsExhausted without a remote call, including
  # when an exception escaped a previous perform and the host redelivered.
  #
  # A second short transaction records the outcome. Exactly true marks
  # the row synced. AdapterError::Permanent and NotImplementedError
  # dead-letter on that attempt. A transient error, any StandardError
  # other than AdapterError::Permanent, or a result other than true
  # records last_error_class and, while attempts is below MAX_ATTEMPTS,
  # re-enqueues outside any transaction at retry_wait (30s, then 2m,
  # 8m, 32m). On that path the fifth failure dead-letters. A missing or
  # non-true result is never treated as synced. The job does not raise
  # for those outcomes. If retry_job raises, or returns a falsy value,
  # the failure is logged by id, attempts, and class, and the row stays
  # pending. ActiveJob rescues EnqueueError inside enqueue and returns
  # false; the logged class is the job's enqueue_error class, or
  # ActiveJob::EnqueueError when that error was not recorded. A sync id
  # that is not visible under the job's tenant returns without a call
  # and without changing the row. Failure logs carry class names, ids,
  # and attempt counts only, never exception messages.
  class ReferralStatusSyncJob < ::ActiveJob::Base
    MAX_ATTEMPTS = 5

    # Prefix of the text key passed to hashtextextended for this job's
    # session advisory lock. A hash collision with an unrelated advisory
    # lock only makes this delivery skip; the row stays pending.
    LOCK_KEY_PREFIX = "corvid.referral_status_sync"

    # A remote result other than exactly true. Named so last_error_class
    # can record it without treating the call as synced.
    class UnconfirmedResult < StandardError; end

    # The referral is not visible under the sync row's tenant.
    class ReferralNotFound < StandardError; end

    # The pending row is already at MAX_ATTEMPTS, so this delivery
    # dead-letters without a remote call.
    class AttemptsExhausted < StandardError; end

    def self.retry_wait(attempts) = 30.seconds * 4**(attempts - 1)

    def perform(sync_id, tenant_identifier)
      Corvid::TenantContext.with_tenant(tenant_identifier) do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          deliver(connection, sync_id)
        end
      end
    end

    private

    def deliver(connection, sync_id)
      locked = false
      begin
        locked = acquire_session_lock(connection, sync_id)
        return log_skipped_locked(sync_id) unless locked

        sync = ReferralStatusSync.find_by(id: sync_id)
        return if sync.nil?
        return unless claim_attempt(sync)

        result = remote_result(sync)
        enqueue_retry(sync) if record_outcome(sync, result)
      ensure
        release_session_lock(connection, sync_id) if locked
      end
    end

    def acquire_session_lock(connection, sync_id)
      sql = "SELECT pg_try_advisory_lock(hashtextextended(?, 0))"
      cast_lock_result(session_lock_value(connection, sql, sync_id))
    end

    def release_session_lock(connection, sync_id)
      sql = "SELECT pg_advisory_unlock(hashtextextended(?, 0))"
      session_lock_value(connection, sql, sync_id)
    end

    def session_lock_value(connection, sql, sync_id)
      quoted = ActiveRecord::Base.sanitize_sql_array([
        sql,
        "#{LOCK_KEY_PREFIX}:#{Integer(sync_id)}"
      ])
      connection.select_value(quoted)
    end

    def cast_lock_result(value)
      return false if value.nil?

      ActiveRecord::Type::Boolean.new.cast(value)
    end

    def claim_attempt(sync)
      claimed = false
      sync.transaction do
        claimed = claim_locked(sync)
      end
      claimed
    end

    def claim_locked(sync)
      sync.lock!
      return false unless sync.state == "pending"
      return dead_letter_attempts_exhausted(sync) if sync.attempts >= MAX_ATTEMPTS

      referral = referral_under_row_tenant(sync)
      return dead_letter_missing_referral(sync) if referral.nil?
      return supersede(sync) if referral.status.to_s != sync.target_status.to_s

      # belongs_to presence would raise and roll the attempt back if the
      # referral was deleted after the visibility check.
      sync.update_columns(attempts: sync.attempts + 1, updated_at: Time.current)
      true
    end

    def referral_under_row_tenant(sync)
      Corvid::TenantContext.with_tenant(sync.tenant_identifier) do
        PrcReferral.find_by(id: sync.prc_referral_id)
      end
    end

    # Checked before the referral is loaded. update! would roll this
    # dead-letter back when the referral is not visible under the row's
    # tenant, the same constraint as a missing referral.
    def dead_letter_attempts_exhausted(sync)
      now = Time.current
      sync.update_columns(
        state: "dead_lettered",
        dead_lettered_at: now,
        last_error_class: AttemptsExhausted.name,
        updated_at: now
      )
      log_failure(sync, AttemptsExhausted)
      false
    end

    # The referral is outside this tenant's scope, so belongs_to
    # presence fails and update! would roll the dead-letter back.
    # The outbox row is still dead-lettered.
    def dead_letter_missing_referral(sync)
      now = Time.current
      sync.update_columns(
        state: "dead_lettered",
        dead_lettered_at: now,
        last_error_class: ReferralNotFound.name,
        updated_at: now
      )
      log_failure(sync, ReferralNotFound)
      false
    end

    # belongs_to presence would raise and roll the supersede back if the
    # referral was deleted after the status check.
    def supersede(sync)
      sync.update_columns(state: "superseded", updated_at: Time.current)
      false
    end

    def remote_result(sync)
      remote_update(sync)
    rescue StandardError, NotImplementedError => error
      error
    end

    def remote_update(sync)
      with_facility(sync.facility_identifier) do
        Corvid.adapter.update_referral(
          sync.referral_identifier,
          chs_approval_status: sync.chs_approval_status
        )
      end
    end

    # Facility for the adapter call only. The previous identifier is
    # restored in ensure, including when the adapter raises.
    def with_facility(identifier)
      previous = Corvid::TenantContext.current_facility_identifier
      Corvid::TenantContext.current_facility_identifier = identifier
      yield
    ensure
      Corvid::TenantContext.current_facility_identifier = previous
    end

    def record_outcome(sync, result)
      sync.with_lock { finish_attempt(sync, result) }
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

    # belongs_to presence would raise and roll the synced write back if
    # the referral was deleted during the remote call.
    def mark_synced(sync)
      now = Time.current
      sync.update_columns(state: "synced", synced_at: now, updated_at: now)
      false
    end

    # save! runs belongs_to presence. A referral deleted during the
    # remote call raises, and the outcome transaction drops
    # last_error_class.
    def retry_or_dead_letter(sync, error)
      if sync.attempts < MAX_ATTEMPTS
        sync.update_columns(
          last_error_class: error_name(error),
          updated_at: Time.current
        )
        log_failure(sync, error)
        true
      else
        dead_letter(sync, error)
      end
    end

    # belongs_to presence would raise and roll last_error_class back if
    # the referral was deleted during the remote call.
    def dead_letter(sync, error)
      now = Time.current
      sync.update_columns(
        state: "dead_lettered",
        dead_lettered_at: now,
        last_error_class: error_name(error),
        updated_at: now
      )
      log_failure(sync, error)
      false
    end

    def enqueue_retry(sync)
      enqueued = retry_job(wait: self.class.retry_wait(sync.attempts))
      log_retry_enqueue_failure(sync, enqueue_error) unless enqueued
    rescue StandardError, NotImplementedError => error
      log_retry_enqueue_failure(sync, error)
    end

    def log_skipped_locked(sync_id)
      Rails.logger.info("ReferralStatusSyncJob skipped_locked id=#{sync_id}")
      nil
    end

    def log_retry_enqueue_failure(sync, error)
      error_class = error ? error.class.name : ActiveJob::EnqueueError.name
      Rails.logger.warn(
        "ReferralStatusSyncJob retry_enqueue_failed id=#{sync.id} attempts=#{sync.attempts} " \
        "error_class=#{error_class}"
      )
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
