# frozen_string_literal: true

require "test_helper"

module Corvid
  class PrcReferralAlternateResourceAutoVerifyTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    TENANT = "tnt_autoverify_enqueue"
    FACILITY = "fac_autoverify_enqueue"
    PATIENT = "pt_autoverify_enqueue"

    setup do
      @verify_calls = []
      verify_calls = @verify_calls
      Corvid.adapter.define_singleton_method(:verify_eligibility) do |patient_identifier, resource_type|
        verify_calls << [ patient_identifier, resource_type ]
        { eligible: false }
      end
    end

    teardown do
      clear_enqueued_jobs
    end

    test "approve_management! enqueues AlternateResourceAutoVerifyJob once with referral id and tenant" do
      referral = with_tenant(TENANT) { referral_in_management_approval! }

      assert_enqueued_with(
        job: AlternateResourceAutoVerifyJob,
        args: [ referral.id, TENANT ]
      ) do
        with_tenant(TENANT) do
          referral.pending_approval_by = "usr_mgr_autoverify"
          assert referral.approve_management!
        end
      end
    end

    test "approve_management! creates no check rows synchronously" do
      referral = with_tenant(TENANT) { referral_in_management_approval! }

      with_tenant(TENANT) do
        referral.pending_approval_by = "usr_mgr_autoverify"
        referral.approve_management!
      end

      assert_equal 0, referral.alternate_resource_checks.count
    end

    test "approve_management! makes no adapter verify_eligibility calls before job drain" do
      referral = with_tenant(TENANT) { referral_in_management_approval! }

      with_tenant(TENANT) do
        referral.pending_approval_by = "usr_mgr_autoverify"
        referral.approve_management!
      end

      assert_empty @verify_calls
    end

    test "outer transaction rollback enqueues no auto verify job" do
      referral = with_tenant(TENANT) { referral_in_management_approval! }

      assert_no_enqueued_jobs only: AlternateResourceAutoVerifyJob do
        with_tenant(TENANT) do
          ActiveRecord::Base.transaction do
            referral.pending_approval_by = "usr_mgr_autoverify"
            assert referral.approve_management!
            raise ActiveRecord::Rollback
          end
        end
      end
    end

    test "perform_later raising still commits alternate_resource_review transition" do
      referral = with_tenant(TENANT) { referral_in_management_approval! }

      with_tenant(TENANT) do
        AlternateResourceAutoVerifyJob.stub(:perform_later, ->(*) { raise StandardError, "enqueue failed" }) do
          assert_nothing_raised do
            referral.pending_approval_by = "usr_mgr_autoverify"
            assert referral.approve_management!
          end
        end

        assert_equal "alternate_resource_review", referral.reload.status
      end
    end

    test "submit! does not enqueue AlternateResourceAutoVerifyJob" do
      referral = with_tenant(TENANT) { draft_referral! }

      assert_no_enqueued_jobs only: AlternateResourceAutoVerifyJob do
        with_tenant(TENANT) { referral.submit! }
      end
    end

    private

    def draft_referral!
      kase = Case.create!(
        patient_identifier: PATIENT,
        lifecycle_status: "intake",
        facility_identifier: FACILITY
      )
      PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_autoverify_enq_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY
      )
    end

    def referral_in_management_approval!
      referral = draft_referral!
      referral.submit!
      referral.begin_eligibility_review!
      complete_non_approval_checklist!(referral)
      referral.request_management_approval!
      assert_equal "management_approval", referral.status
      referral
    end

    def complete_non_approval_checklist!(referral)
      checklist = referral.eligibility_checklist
      EligibilityChecklist::NON_APPROVAL_ITEMS.each do |item|
        fields = EligibilityChecklist::ITEM_FIELDS.fetch(item)
        kwargs = {}
        kwargs[:source] = "test_fixture" if fields.key?(:source)
        kwargs[:by] = "usr_submitter_autoverify" if fields.key?(:by)
        checklist.verify_item!(item, **kwargs)
      end
      referral.reload
    end
  end
end
