# frozen_string_literal: true

require "test_helper"

module Corvid
  class PrcReferralStatusSyncEnqueueTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    TENANT = "tnt_sync_enqueue"
    FACILITY = "fac_sync_enqueue"
    PATIENT = "pt_sync_enqueue"

    setup do
      @adapter_calls = []
      adapter_calls = @adapter_calls
      Corvid.configure { |c| c.on_provenance = nil }
      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, **params|
        adapter_calls << [ identifier, params.dup ]
        true
      end
    end

    teardown do
      Corvid.reset_configuration!
      clear_enqueued_jobs
    end

    test "PrcReferral does not define sync_status_to_ehr" do
      refute PrcReferral.method_defined?(:sync_status_to_ehr)
      refute PrcReferral.private_method_defined?(:sync_status_to_ehr)
    end

    test "authorize! commit enqueues one job creates pending row and makes zero adapter calls before drain" do
      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      assert_enqueued_jobs 1, only: ReferralStatusSyncJob do
        with_tenant(TENANT) { assert referral.authorize! }
      end
      assert_empty @adapter_calls

      with_tenant(TENANT) do
        sync = ReferralStatusSync.find_by!(prc_referral_id: referral.id)
        assert_equal "pending", sync.state
        assert_equal "authorized", sync.target_status
        assert_equal "A", sync.chs_approval_status
        assert_equal ReferralStatusSync.idempotency_key_for(referral, "authorized"), sync.idempotency_key
        assert_equal 1, ReferralStatusSync.where(idempotency_key: sync.idempotency_key).count
        assert_not_nil sync.facility_identifier
        assert_equal FACILITY, sync.facility_identifier
        assert_equal referral.facility_identifier, sync.facility_identifier
      end
    end

    test "mark_denied! commit enqueues one job with denied CHS status" do
      referral = with_tenant(TENANT) { referral_in_eligibility_review! }

      assert_enqueued_jobs 1, only: ReferralStatusSyncJob do
        with_tenant(TENANT) { referral.mark_denied! }
      end
      assert_empty @adapter_calls

      with_tenant(TENANT) do
        sync = ReferralStatusSync.find_by!(prc_referral_id: referral.id)
        assert_equal "denied", sync.target_status
        assert_equal "D", sync.chs_approval_status
        assert_not_nil sync.facility_identifier
        assert_equal FACILITY, sync.facility_identifier
        assert_equal referral.facility_identifier, sync.facility_identifier
      end
    end

    test "mark_deferred! commit enqueues one job with deferred CHS status P" do
      referral = with_tenant(TENANT) { referral_in_priority_assignment_for_deferral! }

      assert_enqueued_jobs 1, only: ReferralStatusSyncJob do
        with_tenant(TENANT) { referral.mark_deferred! }
      end
      assert_empty @adapter_calls

      with_tenant(TENANT) do
        sync = ReferralStatusSync.find_by!(prc_referral_id: referral.id)
        assert_equal "deferred", sync.target_status
        assert_equal "P", sync.chs_approval_status
        assert_not_nil sync.facility_identifier
        assert_equal FACILITY, sync.facility_identifier
        assert_equal referral.facility_identifier, sync.facility_identifier
      end
    end

    test "outer transaction rollback creates no sync row and enqueues no job" do
      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      assert_no_enqueued_jobs only: ReferralStatusSyncJob do
        with_tenant(TENANT) do
          ActiveRecord::Base.transaction do
            assert referral.authorize!
            raise ActiveRecord::Rollback
          end
        end
      end
      perform_enqueued_jobs

      with_tenant(TENANT) do
        assert_nil ReferralStatusSync.find_by(prc_referral_id: referral.id)
      end
      assert_empty @adapter_calls
    end

    test "cancel! creates no sync row and enqueues no job" do
      referral = with_tenant(TENANT) { draft_referral! }

      assert_no_enqueued_jobs only: ReferralStatusSyncJob do
        with_tenant(TENANT) { referral.cancel! }
      end
      perform_enqueued_jobs

      with_tenant(TENANT) do
        assert_nil ReferralStatusSync.find_by(prc_referral_id: referral.id)
      end
      assert_empty @adapter_calls
    end

    test "second find_or_create_by for the same idempotency key leaves one row" do
      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      with_tenant(TENANT) do
        referral.authorize!
        key = ReferralStatusSync.idempotency_key_for(referral, "authorized")

        ReferralStatusSync.find_or_create_by!(idempotency_key: key) do |sync|
          sync.tenant_identifier = TENANT
          sync.facility_identifier = FACILITY
          sync.prc_referral = referral
          sync.referral_identifier = referral.referral_identifier
          sync.target_status = "authorized"
          sync.chs_approval_status = "A"
          sync.state = "pending"
        end

        assert_equal 1, ReferralStatusSync.where(idempotency_key: key).count
      end
    end

    test "raw duplicate insert for idempotency key raises RecordNotUnique" do
      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      with_tenant(TENANT) do
        referral.authorize!
        sync = ReferralStatusSync.find_by!(prc_referral_id: referral.id)
        attrs = sync.attributes.except("id", "created_at", "updated_at")

        assert_raises(ActiveRecord::RecordNotUnique) do
          ReferralStatusSync.insert!(attrs)
        end
      end
    end

    test "duplicate enqueue_referral_status_sync after authorize leaves one row drains to one adapter call" do
      referral = with_tenant(TENANT) { referral_ready_to_authorize! }

      with_tenant(TENANT) { assert referral.authorize! }

      key = with_tenant(TENANT) do
        sync = ReferralStatusSync.find_by!(prc_referral_id: referral.id)
        assert_equal 1, ReferralStatusSync.where(idempotency_key: sync.idempotency_key).count
        sync.idempotency_key
      end

      assert_enqueued_jobs 1, only: ReferralStatusSyncJob do
        with_tenant(TENANT) { referral.send(:enqueue_referral_status_sync, "authorized") }
      end

      with_tenant(TENANT) do
        assert_equal 1, ReferralStatusSync.where(idempotency_key: key).count
      end

      assert_equal 2, enqueued_jobs.count { |job| job[:job] == ReferralStatusSyncJob }

      perform_enqueued_jobs only: ReferralStatusSyncJob
      while enqueued_jobs.any? { |job| job[:job] == ReferralStatusSyncJob }
        perform_enqueued_jobs only: ReferralStatusSyncJob
      end

      assert_equal 1, @adapter_calls.size
      with_tenant(TENANT) do
        sync = ReferralStatusSync.find_by!(prc_referral_id: referral.id)
        assert_equal "synced", sync.state
      end
    end

    test "enqueue failure still commits transition and leaves pending row" do
      referral = with_tenant(TENANT) { referral_in_eligibility_review! }

      with_tenant(TENANT) do
        ReferralStatusSyncJob.stub(:perform_later, ->(*) { raise StandardError, "enqueue blew up" }) do
          assert_nothing_raised { referral.mark_denied! }
        end

        assert_equal "denied", referral.reload.status
        sync = ReferralStatusSync.find_by!(prc_referral_id: referral.id)
        assert_equal "pending", sync.state
      end
      assert_empty @adapter_calls
    end

    test "perform_later returning false still commits transition leaves pending row and logs enqueue failure" do
      referral = with_tenant(TENANT) { referral_in_eligibility_review! }
      logged = []

      with_tenant(TENANT) do
        Rails.logger.stub(:warn, ->(msg) { logged << msg }) do
          ReferralStatusSyncJob.stub(:perform_later, ->(*) { false }) do
            assert_nothing_raised { referral.mark_denied! }
          end
        end

        assert_equal "denied", referral.reload.status
        sync = ReferralStatusSync.find_by!(prc_referral_id: referral.id)
        assert_equal "pending", sync.state
        assert_equal 0, sync.attempts
      end
      assert_empty @adapter_calls

      warn_line = logged.find { |msg| msg.to_s.include?("enqueue failed") }
      assert warn_line, "expected warn log with enqueue failed, got #{logged.inspect}"
      assert_includes warn_line.to_s, "ActiveJob::EnqueueError"
    end

    private

    def draft_referral!
      kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_enqueue_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY
      )
    end

    def referral_in_eligibility_review!
      referral = draft_referral!
      referral.submit!
      referral.begin_eligibility_review!
      referral.reload
    end

    def referral_in_priority_assignment_for_deferral!
      referral = referral_in_eligibility_review!
      complete_checklist_and_management!(referral)
      exhaust_alternate_resources!(referral)
      referral.verify_alternate_resources!
      referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
      referral.reload
    end

    def referral_ready_to_authorize!
      referral = referral_in_priority_assignment_for_deferral!
      referral.update!(medical_priority: 3, estimated_cost: 75_000)
      referral.complete_priority_assignment!
      assert referral.committee_review?, "expected committee_review before authorize"
      referral.reload
    end

    def complete_checklist_and_management!(referral)
      checklist = referral.eligibility_checklist
      EligibilityChecklist::NON_APPROVAL_ITEMS.each do |item|
        fields = EligibilityChecklist::ITEM_FIELDS.fetch(item)
        kwargs = {}
        kwargs[:source] = "test_fixture" if fields.key?(:source)
        kwargs[:by] = "usr_submitter" if fields.key?(:by)
        checklist.verify_item!(item, **kwargs)
      end
      referral.reload
      referral.request_management_approval!
      referral.pending_approval_by = "usr_mgr_enqueue"
      referral.approve_management!
    end
  end
end
