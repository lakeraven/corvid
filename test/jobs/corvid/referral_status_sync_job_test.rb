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

    AMBIENT_FACILITY = "fac_ambient_other"

    teardown do
      Corvid.reset_configuration!
      Corvid::TenantContext.reset!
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

    test "pending row at max attempts dead-letters without adapter call or enqueue" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(
          referral,
          target_status: "authorized",
          chs_approval_status: "A",
          attempts: ReferralStatusSyncJob::MAX_ATTEMPTS
        )
      end

      assert_nothing_raised do
        perform_sync_job!(sync)
      end

      assert_empty @adapter_calls
      assert_enqueued_jobs 0
      with_tenant(TENANT) do
        sync.reload
        assert_equal "dead_lettered", sync.state
        assert_not_nil sync.dead_lettered_at
        assert_equal ReferralStatusSyncJob::MAX_ATTEMPTS, sync.attempts
        assert_equal "Corvid::ReferralStatusSyncJob::AttemptsExhausted", sync.last_error_class
      end
    end

    test "one attempt below max with transient error dead-letters after exactly one adapter call" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(
          referral,
          target_status: "authorized",
          chs_approval_status: "A",
          attempts: ReferralStatusSyncJob::MAX_ATTEMPTS - 1
        )
      end
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << { identifier: identifier, params: params.dup }
        raise AdapterError::Transient, "boundary transient"
      end

      assert_nothing_raised do
        perform_sync_job!(sync)
      end

      assert_equal 1, @adapter_calls.size
      assert_enqueued_jobs 0
      with_tenant(TENANT) do
        sync.reload
        assert_equal "dead_lettered", sync.state
        assert_not_nil sync.dead_lettered_at
        assert_equal ReferralStatusSyncJob::MAX_ATTEMPTS, sync.attempts
        assert_equal "Corvid::AdapterError::Transient", sync.last_error_class
      end
    end

    test "adapter call runs with sync row facility when ambient facility differs" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      observed_facilities = []
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        observed_facilities << Corvid::TenantContext.current_facility_identifier
        adapter_calls << { identifier: identifier, params: params.dup }
        true
      end

      Corvid::TenantContext.reset!
      Corvid::TenantContext.current_tenant_identifier = TENANT
      Corvid::TenantContext.current_facility_identifier = AMBIENT_FACILITY
      perform_sync_job!(sync)

      assert_equal [ FACILITY ], observed_facilities
      assert_equal AMBIENT_FACILITY, Corvid::TenantContext.current_facility_identifier
      with_tenant(TENANT) { sync.reload }
    end

    test "adapter call restores ambient facility after transient error" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      observed_facilities = []
      adapter_calls = @adapter_calls

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        observed_facilities << Corvid::TenantContext.current_facility_identifier
        adapter_calls << { identifier: identifier, params: params.dup }
        raise AdapterError::Transient, "transient for facility restore"
      end

      Corvid::TenantContext.reset!
      Corvid::TenantContext.current_tenant_identifier = TENANT
      Corvid::TenantContext.current_facility_identifier = AMBIENT_FACILITY
      perform_sync_job!(sync)

      assert_equal [ FACILITY ], observed_facilities
      assert_equal AMBIENT_FACILITY, Corvid::TenantContext.current_facility_identifier
      with_tenant(TENANT) { sync.reload }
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

    [ 1, "true", { ok: true }, :ok, nil ].each do |unconfirmed_result|
      test "adapter result #{unconfirmed_result.inspect} leaves row pending with UnconfirmedResult and one retry" do
        referral = with_tenant(TENANT) { build_authorized_referral! }
        sync = with_tenant(TENANT) do
          create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
        end
        adapter_calls = @adapter_calls
        result_value = unconfirmed_result

        Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
          adapter_calls << { identifier: identifier, params: params.dup }
          result_value
        end

        assert_enqueued_jobs(1, only: ReferralStatusSyncJob) do
          perform_sync_job!(sync)
        end

        with_tenant(TENANT) do
          sync.reload
          assert_equal "pending", sync.state
          assert_equal 1, sync.attempts
          assert_equal "Corvid::ReferralStatusSyncJob::UnconfirmedResult", sync.last_error_class
        end
      end
    end

    test "retry_wait schedules 30s 2m 8m 32m for attempts one through four" do
      assert_equal 30.seconds, ReferralStatusSyncJob.retry_wait(1)
      assert_equal 2.minutes, ReferralStatusSyncJob.retry_wait(2)
      assert_equal 8.minutes, ReferralStatusSyncJob.retry_wait(3)
      assert_equal 32.minutes, ReferralStatusSyncJob.retry_wait(4)
    end

    test "after transient failure retry is scheduled at current time plus retry_wait for attempts one" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        raise AdapterError::Transient, "transient once"
      end

      freeze_time do
        perform_sync_job!(sync)

        retry_job = enqueued_jobs.find { |job| job[:job] == ReferralStatusSyncJob }
        assert retry_job, "expected one ReferralStatusSyncJob retry enqueued"
        assert_equal (Time.current + 30.seconds).to_i, retry_job[:at].to_i
      end
    end

    test "wrong tenant argument performs no adapter call and leaves row unchanged" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end

      ReferralStatusSyncJob.perform_now(sync.id, OTHER_TENANT)

      assert_empty @adapter_calls
      with_tenant(TENANT) do
        sync.reload
        assert_equal "pending", sync.state
        assert_equal 0, sync.attempts
      end
    end

    test "referral not visible under sync tenant dead-letters with ReferralNotFound and no adapter call" do
      referral = with_tenant(OTHER_TENANT) { build_terminal_referral_under!(OTHER_TENANT) }
      sync = with_tenant(TENANT) do
        row = ReferralStatusSync.new(
          tenant_identifier: TENANT,
          facility_identifier: FACILITY,
          prc_referral_id: referral.id,
          referral_identifier: referral.referral_identifier,
          target_status: "authorized",
          chs_approval_status: "A",
          idempotency_key: "prc_referral:#{referral.id}:chs_status:authorized",
          state: "pending"
        )
        row.save!(validate: false)
        row
      end

      assert_nothing_raised do
        perform_sync_job!(sync)
      end

      assert_empty @adapter_calls
      with_tenant(TENANT) do
        sync.reload
        assert_equal "dead_lettered", sync.state
        assert_equal "Corvid::ReferralStatusSyncJob::ReferralNotFound", sync.last_error_class
      end
    end

    test "retry_job failure leaves row pending records error class and logs retry_enqueue_failed without message" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      secret = "sensitive enqueue failure detail"
      logged = []
      job = ReferralStatusSyncJob.new(sync.id, TENANT)

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        raise AdapterError::Transient, secret
      end

      Rails.logger.stub(:warn, ->(msg) { logged << msg }) do
        assert_nothing_raised do
          job.stub(:retry_job, ->(*) { raise NotImplementedError, secret }) { job.perform_now }
        end
      end

      with_tenant(TENANT) do
        sync.reload
        assert_equal "pending", sync.state
        assert_equal 1, sync.attempts
        assert_equal "Corvid::AdapterError::Transient", sync.last_error_class
      end
      warn_line = logged.find { |msg| msg.to_s.include?("retry_enqueue_failed") }
      assert warn_line, "expected warn log with retry_enqueue_failed, got #{logged.inspect}"
      refute_includes warn_line.to_s, secret
    end

    test "retry_job returning false logs retry_enqueue_failed with ActiveJob::EnqueueError" do
      referral = with_tenant(TENANT) { build_authorized_referral! }
      sync = with_tenant(TENANT) do
        create_pending_sync!(referral, target_status: "authorized", chs_approval_status: "A")
      end
      secret = "sensitive enqueue failure detail"
      logged = []
      job = ReferralStatusSyncJob.new(sync.id, TENANT)

      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        raise AdapterError::Transient, secret
      end

      Rails.logger.stub(:warn, ->(msg) { logged << msg }) do
        assert_nothing_raised do
          job.stub(:retry_job, ->(*) { false }) { job.perform_now }
        end
      end

      with_tenant(TENANT) do
        sync.reload
        assert_equal "pending", sync.state
        assert_equal 1, sync.attempts
        assert_equal "Corvid::AdapterError::Transient", sync.last_error_class
      end
      warn_line = logged.find { |msg| msg.to_s.include?("retry_enqueue_failed") }
      assert warn_line, "expected warn log with retry_enqueue_failed, got #{logged.inspect}"
      assert_includes warn_line.to_s, "ActiveJob::EnqueueError"
      refute_includes warn_line.to_s, secret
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

    def build_terminal_referral_under!(tenant_identifier, status = "authorized")
      patient = "pt_sync_job_#{SecureRandom.hex(2)}"
      kase = Case.create!(patient_identifier: patient, facility_identifier: FACILITY)
      referral = PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_sync_job_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        tenant_identifier: tenant_identifier,
        status: status
      )
      Corvid.adapter.add_referral(
        referral.referral_identifier,
        patient_identifier: patient,
        status: "pending",
        chs_approval_status: "P",
        estimated_cost: 1_000
      )
      referral
    end

    def build_terminal_referral!(status)
      referral = build_terminal_referral_under!(TENANT, status)
      referral
    end
  end
end
