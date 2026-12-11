# frozen_string_literal: true

module Corvid
  # Runs alternate-resource auto verification after a committed transition
  # into alternate_resource_review.
  #
  # Arguments are the referral id and the tenant captured with that
  # transition. The body runs inside TenantContext.with_tenant of that
  # argument. A missing referral, or one no longer in
  # alternate_resource_review, returns without an adapter call.
  #
  # Exclusion is a session advisory lock on hashtextextended of
  # "corvid.alternate_resource_auto_verify:<id>", taken with
  # pg_try_advisory_lock on one connection held for the whole perform.
  # A run that does not get the lock returns without a payer call.
  # pg_advisory_unlock runs in ensure when the lock was acquired. If the
  # process dies, Postgres drops the session lock with the connection.
  # The payer call runs with no open transaction and no row lock.
  class AlternateResourceAutoVerifyJob < ::ActiveJob::Base
    # Prefix of the text key passed to hashtextextended. A hash collision
    # with an unrelated advisory lock only makes this run skip.
    LOCK_KEY_PREFIX = "corvid.alternate_resource_auto_verify"

    def perform(prc_referral_id, tenant_identifier)
      Corvid::TenantContext.with_tenant(tenant_identifier) do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          verify_with_lock(connection, prc_referral_id)
        end
      end
    end

    private

    def verify_with_lock(connection, prc_referral_id)
      locked = false
      begin
        locked = acquire_session_lock(connection, prc_referral_id)
        return log_skipped_locked(prc_referral_id) unless locked

        run_auto_verification(prc_referral_id)
      ensure
        release_session_lock(connection, prc_referral_id) if locked
      end
    end

    def run_auto_verification(prc_referral_id)
      referral = PrcReferral.find_by(id: prc_referral_id)
      return if referral.nil?
      return unless referral.status.to_s == "alternate_resource_review"

      AlternateResourceAutoVerification.new(adapter: Corvid.adapter).run(referral)
    end

    def acquire_session_lock(connection, prc_referral_id)
      sql = "SELECT pg_try_advisory_lock(hashtextextended(?, 0))"
      cast_lock_result(session_lock_value(connection, sql, prc_referral_id))
    end

    def release_session_lock(connection, prc_referral_id)
      sql = "SELECT pg_advisory_unlock(hashtextextended(?, 0))"
      session_lock_value(connection, sql, prc_referral_id)
    end

    def session_lock_value(connection, sql, prc_referral_id)
      quoted = ActiveRecord::Base.sanitize_sql_array([
        sql,
        "#{LOCK_KEY_PREFIX}:#{Integer(prc_referral_id)}"
      ])
      connection.select_value(quoted)
    end

    def cast_lock_result(value)
      return false if value.nil?

      ActiveRecord::Type::Boolean.new.cast(value)
    end

    def log_skipped_locked(prc_referral_id)
      Rails.logger.info(
        "AlternateResourceAutoVerifyJob skipped_locked id=#{prc_referral_id}"
      )
      nil
    end
  end
end
