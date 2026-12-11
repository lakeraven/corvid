# frozen_string_literal: true

require "test_helper"

module Corvid
  class ReferralStatusSyncJobTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    TENANT = "tnt_sync_job"
    OTHER_TENANT = "tnt_sync_job_other"
    FACILITY = "fac_sync_job"
    PATIENT = "pt_sync_job"

    setup do
      @adapter_calls = []
      adapter_calls = @adapter_calls
      Corvid.configure { |c| c.on_provenance = nil }
      @update_referral_result = true
      update_referral_result = lambda { @update_referral_result }
      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        update_referral_result.call
      end
    end

    teardown do
      Corvid.reset_configuration!
      clear_enqueued_jobs
    end

    test "idempotency_key_for matches record action and terminal status" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      key = ReferralStatusSync.idempotency_key_for(referral, "authorized")
      assert_equal "prc_referral:#{referral.id}:chs_status:authorized", key
    end

    test "transient error then success performs two adapter calls and marks synced" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      transient_raised = false
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        unless transient_raised
          transient_raised = true
          raise AdapterError::Transient, "sensitive detail must not appear in logs"
        end
        true
      end

      ReferralStatusSyncJob.perform_later(sync.id, TENANT)
      drain_sync_jobs!

      assert_equal 2, @adapter_calls.size
      with_tenant(TENANT) do
        sync.reload
        assert_equal "synced", sync.state
        assert_not_nil sync.synced_at
        assert_equal 2, sync.attempts
      end
    end

    test "transient errors through five attempts dead-letter with attempts five and no queued jobs" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        raise AdapterError::Transient, "still transient"
      end

      assert_enqueued_jobs(1, only: ReferralStatusSyncJob) do
        ReferralStatusSyncJob.perform_later(sync.id, TENANT)
      end
      drain_sync_jobs!

      assert_equal ReferralStatusSyncJob::MAX_ATTEMPTS, @adapter_calls.size
      with_tenant(TENANT) do
        sync.reload
        assert_equal "dead_lettered", sync.state
        assert_equal ReferralStatusSyncJob::MAX_ATTEMPTS, sync.attempts
        assert_not_nil sync.dead_lettered_at
        assert_equal "Corvid::AdapterError::Transient", sync.last_error_class
      end
      assert_enqueued_jobs 0
    end

    test "non-adapter StandardError retries until dead-lettered" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        raise StandardError, "network blip"
      end

      ReferralStatusSyncJob.perform_later(sync.id, TENANT)
      drain_sync_jobs!

      with_tenant(TENANT) do
        sync.reload
        assert_equal "dead_lettered", sync.state
        assert_equal ReferralStatusSyncJob::MAX_ATTEMPTS, adapter_calls.size
        assert_equal "StandardError", sync.last_error_class
      end
    end

    test "permanent adapter error dead-letters after one call without re-enqueue" do
      referral = with_tenant(TENANT) { build_terminal_referral!("denied") }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "denied", chs_approval_status: "D")
      end
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        raise AdapterError::Permanent, "permanent write failure"
      end

      perform_sync_job!(sync)

      assert_equal 1, @adapter_calls.size
      with_tenant(TENANT) do
        sync.reload
        assert_equal "dead_lettered", sync.state
        assert_equal "Corvid::AdapterError::Permanent", sync.last_error_class
      end
      assert_enqueued_jobs 0
    end

    test "NotImplementedError dead-letters after one call like permanent errors" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        raise NotImplementedError, "adapter does not own referrals"
      end

      perform_sync_job!(sync)

      assert_equal 1, @adapter_calls.size
      with_tenant(TENANT) do
        sync.reload
        assert_equal "dead_lettered", sync.state
        assert_equal "NotImplementedError", sync.last_error_class
      end
      assert_enqueued_jobs 0
    end

    test "false adapter result never marks synced and dead-letters after max attempts" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        false
      end

      ReferralStatusSyncJob.perform_later(sync.id, TENANT)
      drain_sync_jobs!

      with_tenant(TENANT) do
        sync.reload
        assert_not_equal "synced", sync.state
        assert_equal "dead_lettered", sync.state
        assert_equal ReferralStatusSyncJob::MAX_ATTEMPTS, @adapter_calls.size
        assert_equal "Corvid::ReferralStatusSyncJob::UnconfirmedResult", sync.last_error_class
      end
    end

    test "already synced row performed again makes zero adapter calls" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(
          referral,
          target_status: "authorized",
          chs_approval_status: "A",
          state: "synced",
          synced_at: Time.current,
          attempts: 1
        )
      end

      perform_sync_job!(sync)

      assert_empty @adapter_calls
    end

    test "referral status drift supersedes row without adapter call" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      with_tenant(TENANT) { referral.update_column(:status, "denied") }

      perform_sync_job!(sync)

      assert_empty @adapter_calls
      with_tenant(TENANT) do
        assert_equal "superseded", sync.reload.state
      end
    end

    test "adapter call runs under sync tenant when ambient tenant differs" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      observed_tenants = []
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        observed_tenants << Corvid::TenantContext.current_tenant_identifier
        adapter_calls << { identifier: identifier, params: params.dup }
        true
      end

      Corvid::TenantContext.reset!
      Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
      perform_sync_job!(sync)

      assert_equal [ TENANT ], observed_tenants
      with_tenant(TENANT) { sync.reload }
    end

    test "adapter call runs under sync tenant when ambient tenant is unset" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      observed_tenants = []
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        observed_tenants << Corvid::TenantContext.current_tenant_identifier
        adapter_calls << { identifier: identifier, params: params.dup }
        true
      end

      Corvid::TenantContext.reset!
      perform_sync_job!(sync)

      assert_equal [ TENANT ], observed_tenants
      with_tenant(TENANT) { sync.reload }
    end

    test "missing sync row performs nothing and does not raise" do
      assert_nothing_raised do
        ReferralStatusSyncJob.perform_now(0, TENANT)
      end
      assert_empty @adapter_calls
    end

    test "logs on transient failure do not include exception message" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      secret = "pt_secret_phi_token"
      logged = []

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        raise AdapterError::Transient, secret
      end

      Rails.logger.stub(:warn, ->(msg) { logged << msg }) do
        Rails.logger.stub(:error, ->(msg) { logged << msg }) do
          ReferralStatusSyncJob.perform_later(sync.id, TENANT)
          drain_sync_jobs!
        end
      end

      logged.each do |message|
        refute_includes message.to_s, secret
      end
    end

    private

    def drain_sync_jobs!
      max_passes = ReferralStatusSyncJob::MAX_ATTEMPTS + 2
      max_passes.times do
        break unless enqueued_jobs.any? { |job| job[:job] == ReferralStatusSyncJob }

        perform_enqueued_jobs(only: ReferralStatusSyncJob)
      end
      return unless enqueued_jobs.any? { |job| job[:job] == ReferralStatusSyncJob }

      flunk "ReferralStatusSyncJob still enqueued after #{max_passes} drain passes"
    end

    def perform_sync_job!(sync)
      ReferralStatusSyncJob.perform_now(sync.id, TENANT)
    end

    def create_pending_sync!(referral, target_status:, chs_approval_status:, **attrs)
      ReferralStatusSync.create!(
        {
          tenant_identifier: TENANT,
          facility_identifier: FACILITY,
          prc_referral: referral,
          referral_identifier: referral.referral_identifier,
          target_status: target_status,
          chs_approval_status: chs_approval_status,
          idempotency_key: ReferralStatusSync.idempotency_key_for(referral, target_status),
          state: "pending"
        }.merge(attrs)
      )
    end

    def build_authorized_referral!
      build_terminal_referral!("authorized")
    end

    def build_terminal_referral!(status)
      kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
      referral = PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_sync_job_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        tenant_identifier: TENANT,
        status: status
      )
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
