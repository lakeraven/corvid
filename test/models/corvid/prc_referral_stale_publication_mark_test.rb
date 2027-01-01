# frozen_string_literal: true

require "test_helper"
require_relative "../../support/prc_referral_workflow_steps"

# Issue #668 / PR #689 finding 3: a publication mark from an unsaved AASM event
# must not survive reload or attribute restore and poison a later direct status
# write into syncing to the EHR.
module Corvid
  class PrcReferralStalePublicationMarkTest < ActiveSupport::TestCase
    include PrcReferralWorkflowSteps
    include ActiveJob::TestHelper

    TENANT = "tnt_stale_mark"
    FACILITY = "fac_stale_mark"
    PATIENT = "pt_test_668"

    teardown do
      Corvid.reset_configuration!
    end

    test "non-bang authorize discarded by reload does not publish on direct status update" do
      ehr_updates = []
      provenance_activities = []
      configure_trackers!(ehr_updates, provenance_activities)

      with_tenant(TENANT) do
        referral = referral_ready_to_authorize!

        assert referral.authorize
        referral.reload
        referral.update!(status: "authorized")

        assert_equal "authorized", referral.reload.status
        perform_enqueued_jobs
        assert_nil ReferralStatusSync.find_by(prc_referral_id: referral.id)
        assert_empty authorized_ehr_syncs(ehr_updates),
          "direct status write after discarded event must not sync, got #{ehr_updates.inspect}"
        assert_empty provenance_activities,
          "direct status write after discarded event must not record provenance, got #{provenance_activities.inspect}"
      end
    end

    test "non-bang authorize discarded by restore_attributes does not publish on direct status update" do
      ehr_updates = []
      provenance_activities = []
      configure_trackers!(ehr_updates, provenance_activities)

      with_tenant(TENANT) do
        referral = referral_ready_to_authorize!

        assert referral.authorize
        referral.restore_attributes
        referral.update!(status: "authorized")

        assert_equal "authorized", referral.reload.status
        perform_enqueued_jobs
        assert_nil ReferralStatusSync.find_by(prc_referral_id: referral.id)
        assert_empty authorized_ehr_syncs(ehr_updates),
          "direct status write after restore_attributes must not sync, got #{ehr_updates.inspect}"
        assert_empty provenance_activities,
          "direct status write after restore_attributes must not record provenance, got #{provenance_activities.inspect}"
      end
    end

    private

    def configure_trackers!(ehr_updates, provenance_activities)
      Corvid.configure do |c|
        c.on_provenance = ->(**attrs) { provenance_activities << attrs[:activity] }
      end
      Corvid.adapter.define_singleton_method(:update_referral) do |identifier, params|
        ehr_updates << [ identifier, params.dup ]
        true
      end
    end

    def authorized_ehr_syncs(updates)
      updates.select { |(_, params)| params[:chs_approval_status] == "A" }
    end

    def draft_referral!
      super(prefix: "rf_stale_668_", hex: 3)
    end

    def complete_checklist_and_management!(referral)
      super(referral, approver: "usr_mgr_stale_668")
    end
  end
end
