# frozen_string_literal: true

require "test_helper"

module Corvid
  # Regression: authorize / deny / defer enqueue ReferralStatusSyncJob after commit.
  # NotImplementedError from the adapter must dead-letter the sync row without
  # aborting the committed transition.
  class PrcReferralSyncTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    TENANT = "tnt_sync"
    FACILITY = "fac_sync"

    setup do
      @original_adapter = Corvid.adapter
    end

    teardown do
      Corvid.reset_configuration!
      Corvid.configure { |c| c.adapter = @original_adapter }
    end

    test "mark_denied! with NotImplementedError from adapter dead-letters sync after jobs run" do
      with_tenant(TENANT) do
        referral = referral_in(:eligibility_review)
        swap_adapter(update_referral: ->(*) { raise NotImplementedError, "not my table" })
        assert_nothing_raised { referral.mark_denied! }
        perform_enqueued_jobs

        assert_equal "denied", referral.reload.status
        sync = Corvid::ReferralStatusSync.find_by!(prc_referral_id: referral.id)
        assert_equal "dead_lettered", sync.state
        assert_equal "NotImplementedError", sync.last_error_class
      end
    end

    test "complete_priority_assignment! that authorizes syncs authorized CHS status once after commit" do
      updates = []
      Corvid.configure { |c| c.on_provenance = nil }

      with_tenant(TENANT) do
        travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
          referral = referral_ready_for_priority_completion
          record_priority_review!(referral)
          Corvid.adapter.define_singleton_method(:update_referral) do |identifier, params|
            updates << [ identifier, params.dup ]
            true
          end

          assert referral.complete_priority_assignment!
          perform_enqueued_jobs
          assert_equal "authorized", referral.reload.status

          authorized_syncs = updates.select { |(_, params)| params[:chs_approval_status] == "A" }
          assert_equal 1, authorized_syncs.size,
            "expected exactly one authorized CHS sync after complete_priority_assignment!, got #{updates.inspect}"
          assert_equal referral.referral_identifier, authorized_syncs.first.first
        end
      end
    end

    test "mark_denied! completes when adapter raises NotImplementedError" do
      with_tenant(TENANT) do
        referral = referral_in(:eligibility_review)
        swap_adapter(update_referral: ->(*) { raise NotImplementedError, "not my table" })
        assert_nothing_raised { referral.mark_denied! }
        assert_equal "denied", referral.reload.status
      end
    end

    private

    def build_draft_referral
      kase = Case.create!(patient_identifier: "pt_sync", facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        estimated_cost: 5_000
      )
    end

    def referral_in(target)
      r = build_draft_referral
      Corvid.adapter.add_referral(r.referral_identifier,
        patient_identifier: "pt_sync", status: "pending",
        estimated_cost: 5_000, emergent: false, urgent: false,
        chs_approval_status: "P", service_requested: "TEST")
      r.submit!
      r.begin_eligibility_review!
      r if target == :eligibility_review
    end

    def referral_ready_for_priority_completion
      referral = build_draft_referral
      Corvid.adapter.add_referral(referral.referral_identifier,
        patient_identifier: "pt_sync", status: "pending",
        estimated_cost: 5_000, emergent: false, urgent: false,
        chs_approval_status: "P", service_requested: "TEST")
      referral.submit!
      referral.begin_eligibility_review!
      checklist = referral.eligibility_checklist
      Corvid::EligibilityChecklist::NON_APPROVAL_ITEMS.each do |item|
        fields = Corvid::EligibilityChecklist::ITEM_FIELDS.fetch(item)
        kwargs = {}
        kwargs[:source] = "test_fixture" if fields.key?(:source)
        kwargs[:by] = "usr_submitter" if fields.key?(:by)
        checklist.verify_item!(item, **kwargs)
      end
      referral.reload
      referral.request_management_approval!
      referral.pending_approval_by = "usr_mgr"
      referral.approve_management!
      exhaust_alternate_resources!(referral)
      referral.verify_alternate_resources!
      referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
      referral.reload
    end

    def swap_adapter(update_referral:)
      mock = Object.new
      mock.define_singleton_method(:update_referral, &update_referral)
      Corvid.configure { |c| c.adapter = mock }
    end
  end
end
