# frozen_string_literal: true

require "test_helper"

module Corvid
  class ReferralStatusSyncJobConcurrencyTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    self.use_transactional_tests = false

    TENANT = "tnt_sync_job_concurrency"
    FACILITY = "fac_sync_job_concurrency"
    PATIENT = "pt_sync_job_concurrency"

    setup do
      @created_sync_ids = []
      @created_referral_ids = []
      @adapter_calls = []
      adapter_calls = @adapter_calls
      Corvid.configure { |c| c.on_provenance = nil }
      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        true
      end
    end

    teardown do
      Corvid.reset_configuration!
      clear_enqueued_jobs
      delete_created_fixture_rows!
    end

    test "adapter call runs with zero open Active Record transactions" do
      referral = with_tenant(TENANT) { build_terminal_referral! }
      sync = with_tenant(TENANT) { create_pending_sync!(referral) }
      open_during_call = nil

      adapter_calls = @adapter_calls
      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        open_during_call = ActiveRecord::Base.connection.open_transactions
        adapter_calls << { identifier: identifier, params: params.dup }
        true
      end

      ReferralStatusSyncJob.perform_now(sync.id, TENANT)

      assert_equal 0, open_during_call
    end

    test "attempt count is committed before adapter call visible from another connection" do
      referral = with_tenant(TENANT) { build_terminal_referral! }
      sync = with_tenant(TENANT) { create_pending_sync!(referral) }
      attempts_during_call = nil
      thread_finished = nil
      thread_error = nil
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        reader_thread = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActiveRecord::Base.connection.execute("SET lock_timeout = '3s'")
            begin
              Corvid::TenantContext.with_tenant(TENANT) { ReferralStatusSync.find(sync.id).attempts }
            ensure
              ActiveRecord::Base.connection.execute("RESET lock_timeout")
            end
          end
        end
        thread_finished = reader_thread.join(15)
        if thread_finished
          begin
            attempts_during_call = reader_thread.value
          rescue => e
            thread_error = e
          end
        end
        adapter_calls << { identifier: identifier, params: params.dup }
        true
      end

      ReferralStatusSyncJob.perform_now(sync.id, TENANT)

      assert thread_finished, "other-connection thread did not finish"
      assert_nil thread_error,
                 "other-connection thread raised #{thread_error.class}: #{thread_error}"
      assert_equal 1, attempts_during_call
    end

    test "advisory lock released after successful perform visible from another connection" do
      referral = with_tenant(TENANT) { build_terminal_referral! }
      sync = with_tenant(TENANT) { create_pending_sync!(referral) }
      main_backend_pid = nil
      lock_acquired = nil
      thread_finished = nil
      thread_error = nil

      adapter_calls = @adapter_calls
      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        true
      end

      ActiveRecord::Base.lease_connection
      main_backend_pid = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
      begin
        ReferralStatusSyncJob.perform_now(sync.id, TENANT)

        lock_thread = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActiveRecord::Base.connection.execute("SET lock_timeout = '3s'")
            begin
              checker_pid = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
              assert_not_equal main_backend_pid, checker_pid,
                "checker must use a different Postgres session than the job"
              lock_acquired = try_advisory_lock_for_sync(sync.id)
            ensure
              ActiveRecord::Base.connection.execute("RESET lock_timeout")
            end
          end
        end
        thread_finished = lock_thread.join(15)
        if thread_finished
          begin
            lock_thread.value
          rescue => e
            thread_error = e
          end
        end
      ensure
        ActiveRecord::Base.release_connection
      end

      assert thread_finished, "advisory-lock thread did not finish"
      assert_nil thread_error,
                 "advisory-lock thread raised #{thread_error.class}: #{thread_error}"
      assert lock_acquired, "expected pg_try_advisory_lock to succeed after perform returned"
    end

    test "advisory lock released after transient failure visible from another connection" do
      referral = with_tenant(TENANT) { build_terminal_referral! }
      sync = with_tenant(TENANT) { create_pending_sync!(referral) }
      main_backend_pid = nil
      lock_acquired = nil
      thread_finished = nil
      thread_error = nil

      adapter_calls = @adapter_calls
      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        Corvid::TenantContext.with_tenant(TENANT) do
          adapter_calls << { identifier: identifier, params: params.dup }
          raise AdapterError::Transient, "transient during lock test"
        end
      end

      ActiveRecord::Base.lease_connection
      main_backend_pid = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
      begin
        ReferralStatusSyncJob.perform_now(sync.id, TENANT)

        lock_thread = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActiveRecord::Base.connection.execute("SET lock_timeout = '3s'")
            begin
              checker_pid = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
              assert_not_equal main_backend_pid, checker_pid,
                "checker must use a different Postgres session than the job"
              lock_acquired = try_advisory_lock_for_sync(sync.id)
            ensure
              ActiveRecord::Base.connection.execute("RESET lock_timeout")
            end
          end
        end
        thread_finished = lock_thread.join(15)
        if thread_finished
          begin
            lock_thread.value
          rescue => e
            thread_error = e
          end
        end
      ensure
        ActiveRecord::Base.release_connection
      end

      assert thread_finished, "advisory-lock thread did not finish"
      assert_nil thread_error,
                 "advisory-lock thread raised #{thread_error.class}: #{thread_error}"
      assert lock_acquired, "expected pg_try_advisory_lock to succeed after perform returned"
    end

    test "concurrent perform during adapter call excludes second delivery to one adapter call" do
      referral = with_tenant(TENANT) { build_terminal_referral! }
      sync = with_tenant(TENANT) { create_pending_sync!(referral) }
      first_call = true
      thread_finished = nil
      thread_error = nil
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        if first_call
          first_call = false
          concurrent_thread = Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              ActiveRecord::Base.connection.execute("SET lock_timeout = '3s'")
              begin
                ReferralStatusSyncJob.perform_now(sync.id, TENANT)
              ensure
                ActiveRecord::Base.connection.execute("RESET lock_timeout")
              end
            end
          end
          thread_finished = concurrent_thread.join(15)
          if thread_finished
            begin
              concurrent_thread.value
            rescue => e
              thread_error = e
            end
          end
        end
        adapter_calls << { identifier: identifier, params: params.dup }
        true
      end

      ReferralStatusSyncJob.perform_now(sync.id, TENANT)

      assert thread_finished, "other-connection thread did not finish"
      assert_nil thread_error,
                 "other-connection thread raised #{thread_error.class}: #{thread_error}"
      assert_equal 1, adapter_calls.size
      with_tenant(TENANT) do
        sync.reload
        assert_equal "synced", sync.state
        assert_equal 1, sync.attempts
      end
    end

    private

    def try_advisory_lock_for_sync(sync_id)
      lock_key = "#{ReferralStatusSyncJob::LOCK_KEY_PREFIX}:#{Integer(sync_id)}"
      connection = ActiveRecord::Base.connection
      lock_sql = ActiveRecord::Base.sanitize_sql_array([
        "SELECT pg_try_advisory_lock(hashtextextended(?, 0))",
        lock_key
      ])
      acquired = connection.select_value(lock_sql)
      return false unless ActiveRecord::Type::Boolean.new.cast(acquired)

      unlock_sql = ActiveRecord::Base.sanitize_sql_array([
        "SELECT pg_advisory_unlock(hashtextextended(?, 0))",
        lock_key
      ])
      ActiveRecord::Type::Boolean.new.cast(connection.select_value(unlock_sql))
    end

    def delete_created_fixture_rows!
      sync_ids = @created_sync_ids
      ReferralStatusSync.unscoped.where(id: sync_ids).delete_all if sync_ids.present?

      ids = @created_referral_ids
      return if ids.blank?

      CommitteeReview.unscoped.where(prc_referral_id: ids).delete_all
      AlternateResourceCheck.unscoped.where(prc_referral_id: ids).delete_all
      EligibilityChecklist.unscoped.where(prc_referral_id: ids).delete_all
      case_ids = PrcReferral.unscoped.where(id: ids).pluck(:case_id)
      ReferralStatusSync.unscoped.where(prc_referral_id: ids).delete_all
      PrcReferral.unscoped.where(id: ids).delete_all
      Case.unscoped.where(id: case_ids).delete_all
      @created_sync_ids = []
      @created_referral_ids = []
    end

    def create_pending_sync!(referral)
      sync = ReferralStatusSync.create!(
        tenant_identifier: TENANT,
        facility_identifier: FACILITY,
        prc_referral: referral,
        referral_identifier: referral.referral_identifier,
        target_status: "authorized",
        chs_approval_status: "A",
        idempotency_key: ReferralStatusSync.idempotency_key_for(referral, "authorized"),
        state: "pending"
      )
      @created_sync_ids << sync.id
      sync
    end

    def build_terminal_referral!
      kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
      referral = PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_sync_conc_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        tenant_identifier: TENANT,
        status: "authorized"
      )
      @created_referral_ids << referral.id
      Corvid.adapter.add_referral(
        referral.referral_identifier,
        patient_identifier: PATIENT,
        status: "pending",
        chs_approval_status: "P",
        estimated_cost: 1_000
      )
      referral
    end
  end
end
