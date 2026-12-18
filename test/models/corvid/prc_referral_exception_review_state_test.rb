# frozen_string_literal: true

require "test_helper"

# Issue #503: exception_review was declared on the PrcReferral state machine and
# used as a source state, but no event entered it. These tests specify the
# wiring: an explicit, guarded entry (begin_exception_review), an exit that
# needs a recorded approval (complete_exception_review), and no way round the
# review through request_management_approval.
#
# Grace period: the MockAdapter installed by test_helper reports 72 hours.
module Corvid
  class PrcReferralExceptionReviewStateTest < ActiveSupport::TestCase
    TENANT = "tnt_exc_state"
    FACILITY = "fac_exc_state"

    # -- helpers -------------------------------------------------------------

    def in_tenant(&block)
      with_tenant(TENANT, &block)
    end

    # Lateness is the notification measured against the care (#503 decision):
    # by default the care began 180 hours ago and the notification came 80
    # hours after it, 100 hours ago. That is late by 8 hours over the grace
    # period whenever the referral is worked.
    def build_referral(status: "eligibility_review", emergency: true,
                       service_start: 180.hours.ago, notification_date: 100.hours.ago, **attrs)
      kase = Case.create!(
        patient_identifier: "pt_exc_state_#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY
      )
      PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_exc_state_#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY,
        emergency_flag: emergency,
        service_start: service_start,
        notification_date: notification_date,
        status: status,
        **attrs
      )
    end

    # Notified 10 hours after the care began, and worked 10 hours after that.
    def build_timely_referral(**attrs)
      build_referral(service_start: 20.hours.ago, notification_date: 10.hours.ago, **attrs)
    end

    # Isolates the exception-review guard from the checklist guard: the
    # checklist predicate alone is forced to pass on this instance.
    def with_checklist_guard_passing(referral)
      referral.define_singleton_method(:checklist_items_except_approval_complete?) { true }
      referral
    end

    def persisted_status(referral)
      PrcReferral.unscoped.where(id: referral.id).pick(:status)
    end

    # -- 1. begin_exception_review: eligibility_review -> exception_review ----

    test "late emergency referral in eligibility_review may begin exception review and lands in exception_review" do
      in_tenant do
        referral = build_referral
        assert referral.requires_exception_review?, "setup: an emergency notified 80h after care must require exception review"
        assert_equal "late", referral.notification_status, "setup: late by delay, not by a missing value"

        assert referral.may_begin_exception_review?
        assert referral.begin_exception_review!
        assert_equal "exception_review", referral.status
        assert_equal "exception_review", persisted_status(referral)
      end
    end

    test "emergency referral with no notification date may begin exception review" do
      in_tenant do
        referral = build_referral(notification_date: nil)
        assert referral.requires_exception_review?, "setup: missing notification date must require exception review"

        assert referral.may_begin_exception_review?
        assert referral.begin_exception_review!
        assert_equal "exception_review", persisted_status(referral)
      end
    end

    test "begin_exception_review is refused for a non-emergency referral" do
      in_tenant do
        referral = build_referral(emergency: false)

        refute referral.may_begin_exception_review?
        refute referral.begin_exception_review!
        assert_equal "eligibility_review", persisted_status(referral)
      end
    end

    test "begin_exception_review is refused for a timely emergency referral" do
      in_tenant do
        referral = build_timely_referral
        assert_equal "timely", referral.notification_status, "setup: notified 10h after care"

        refute referral.may_begin_exception_review?
        refute referral.begin_exception_review!
        assert_equal "eligibility_review", persisted_status(referral)
      end
    end

    test "begin_exception_review is refused once the exception is already approved" do
      in_tenant do
        referral = build_referral(exception_approved: true)
        assert referral.requires_exception_review?, "setup: still a late emergency"

        refute referral.may_begin_exception_review?
        refute referral.begin_exception_review!
        assert_equal "eligibility_review", persisted_status(referral)
      end
    end

    test "begin_exception_review is refused from states other than eligibility_review" do
      in_tenant do
        %w[draft submitted management_approval].each do |status|
          referral = build_referral(status: status)

          refute referral.may_begin_exception_review?, "must not be allowed from #{status}"
          refute referral.begin_exception_review!, "must not fire from #{status}"
          assert_equal status, persisted_status(referral)
        end
      end
    end

    test "ReferralWorkflow knows begin_exception_review and complete_exception_review" do
      in_tenant do
        late = build_referral
        timely = build_timely_referral

        assert_includes ReferralWorkflow::EVENTS, :begin_exception_review
        assert_includes ReferralWorkflow::EVENTS, :complete_exception_review
        assert ReferralWorkflow.new(late).can_fire?(:begin_exception_review)
        refute ReferralWorkflow.new(timely).can_fire?(:begin_exception_review)

        assert ReferralWorkflow.new(late).fire!(:begin_exception_review)
        assert_equal "exception_review", persisted_status(late)
      end
    end

    # -- 2. complete_exception_review: exception_review -> eligibility_review --

    test "complete_exception_review is refused without a recorded approval" do
      in_tenant do
        [ nil, false ].each do |approved|
          referral = build_referral(status: "exception_review", exception_approved: approved)

          refute referral.may_complete_exception_review?, "exception_approved=#{approved.inspect} is not an approval"
          refute referral.complete_exception_review!
          assert_equal "exception_review", persisted_status(referral)
        end
      end
    end

    test "complete_exception_review returns an approved referral to eligibility_review" do
      in_tenant do
        referral = build_referral(status: "exception_review", exception_approved: true)

        assert referral.may_complete_exception_review?
        assert referral.complete_exception_review!
        assert_equal "eligibility_review", referral.status
        assert_equal "eligibility_review", persisted_status(referral)
      end
    end

    # -- 3. approve_exception_review! ----------------------------------------

    test "approve_exception_review! in exception_review records the approval and returns to eligibility_review" do
      in_tenant do
        referral = build_referral(status: "exception_review")

        referral.approve_exception_review!(rationale: "Remote transport delay", approved_by: "pr_exc_state_001")

        assert_equal "eligibility_review", referral.status
        referral.reload
        assert_equal "eligibility_review", referral.status
        assert_equal true, referral.exception_approved
        assert_equal "pr_exc_state_001", referral.exception_reviewed_by_identifier
        refute_nil referral.exception_reviewed_at
        refute_nil referral.exception_rationale_token
      end
    end

    test "approve_exception_review! in eligibility_review records the approval, stays put, and closes the entry" do
      in_tenant do
        referral = build_referral

        referral.approve_exception_review!(rationale: "Remote transport delay", approved_by: "pr_exc_state_001")
        referral.reload

        assert_equal "eligibility_review", referral.status
        assert_equal true, referral.exception_approved
        refute_nil referral.exception_reviewed_at
        # Approved exceptions do not need to enter the review state again.
        refute referral.may_begin_exception_review?
      end
    end

    # -- 4. deny_exception_review! -------------------------------------------

    test "deny_exception_review! on a referral that entered exception_review through the event ends in denied" do
      in_tenant do
        referral = build_referral
        assert referral.begin_exception_review!
        assert_equal "exception_review", referral.status

        referral.deny_exception_review!(rationale: "Delay not justified", denied_by: "pr_exc_state_001")

        assert_equal "denied", referral.reload.status
        assert_equal false, referral.exception_approved
      end
    end

    # -- 5. No bypass through request_management_approval ---------------------

    test "request_management_approval is refused while exception review is pending even with the checklist complete" do
      in_tenant do
        pending_review = with_checklist_guard_passing(build_referral)
        control = with_checklist_guard_passing(build_referral(emergency: false))
        assert pending_review.requires_exception_review?, "setup: exception review must be pending"

        # Control: same checklist state, no exception review needed.
        assert control.may_request_management_approval?, "setup: checklist guard must pass for the control"

        refute pending_review.may_request_management_approval?,
          "a late emergency referral must not reach management approval before its exception review"
        refute pending_review.request_management_approval!
        assert_equal "eligibility_review", persisted_status(pending_review)

        assert control.request_management_approval!
        assert_equal "management_approval", persisted_status(control)
      end
    end

    test "request_management_approval is refused for an emergency referral with no notification date" do
      in_tenant do
        referral = with_checklist_guard_passing(build_referral(notification_date: nil))

        refute referral.may_request_management_approval?
        refute referral.request_management_approval!
        assert_equal "eligibility_review", persisted_status(referral)
      end
    end

    test "request_management_approval is refused when the exception was reviewed and not approved" do
      in_tenant do
        referral = with_checklist_guard_passing(build_referral(exception_approved: false))

        refute referral.may_request_management_approval?
        refute referral.request_management_approval!
        assert_equal "eligibility_review", persisted_status(referral)
      end
    end

    test "request_management_approval is no longer blocked once the exception is approved" do
      in_tenant do
        referral = with_checklist_guard_passing(build_referral)
        refute referral.may_request_management_approval?, "blocked while the exception review is pending"

        referral.approve_exception_review!(rationale: "Remote transport delay", approved_by: "pr_exc_state_001")

        assert referral.may_request_management_approval?
        assert referral.request_management_approval!
        assert_equal "management_approval", persisted_status(referral)
      end
    end

    # -- 6. Nothing moves silently -------------------------------------------

    test "begin_eligibility_review! on a late emergency referral lands in eligibility_review and entry stays explicit" do
      in_tenant do
        referral = build_referral(status: "draft")
        assert referral.submit!
        assert referral.begin_eligibility_review!

        assert_equal "eligibility_review", referral.status
        assert_equal "eligibility_review", persisted_status(referral)
        # The exception review is entered by its own event, not as a side effect.
        assert referral.may_begin_exception_review?
      end
    end

    # -- 7. approve_exception_review! decides on the current row --------------

    test "approve_exception_review! through a stale instance does not resurrect a denied referral" do
      in_tenant do
        stale = build_referral(status: "exception_review")
        PrcReferral.find(stale.id).deny_exception_review!(rationale: "Delay not justified", denied_by: "pr_exc_state_002")
        assert_equal "denied", persisted_status(stale), "setup: the row must be denied"
        assert_equal "exception_review", stale.status, "setup: the first instance must be stale"

        assert_raises(StandardError) do
          stale.approve_exception_review!(rationale: "Remote transport delay", approved_by: "pr_exc_state_001")
        end

        row = PrcReferral.find(stale.id)
        assert_equal "denied", row.status
        assert_equal false, row.exception_approved
        assert_equal "pr_exc_state_002", row.exception_reviewed_by_identifier
      end
    end

    test "approve_exception_review! through a stale instance does not resurrect a cancelled referral" do
      in_tenant do
        stale = build_referral(status: "exception_review")
        assert PrcReferral.find(stale.id).cancel!
        assert_equal "cancelled", persisted_status(stale), "setup: the row must be cancelled"
        assert_equal "exception_review", stale.status, "setup: the first instance must be stale"

        assert_raises(StandardError) do
          stale.approve_exception_review!(rationale: "Remote transport delay", approved_by: "pr_exc_state_001")
        end

        row = PrcReferral.find(stale.id)
        assert_equal "cancelled", row.status
        assert_nil row.exception_approved
        assert_nil row.exception_reviewed_at
      end
    end

    test "approve_exception_review! through an instance loaded before the review began still exits exception_review" do
      in_tenant do
        stale = build_referral
        assert PrcReferral.find(stale.id).begin_exception_review!
        assert_equal "exception_review", persisted_status(stale), "setup: the row must be in exception_review"
        assert_equal "eligibility_review", stale.status, "setup: the first instance must be stale"

        stale.approve_exception_review!(rationale: "Remote transport delay", approved_by: "pr_exc_state_001")

        row = PrcReferral.find(stale.id)
        assert_equal true, row.exception_approved
        assert_equal "pr_exc_state_001", row.exception_reviewed_by_identifier
        refute_nil row.exception_reviewed_at
        assert_equal "eligibility_review", row.status,
          "the decision must use the current row, not the stale in-memory status"
      end
    end

    # -- 8. approve_exception_review! is atomic -------------------------------

    test "approve_exception_review! records nothing when the exit transition cannot be saved" do
      in_tenant do
        referral = build_referral(status: "exception_review")
        referral.define_singleton_method(:complete_exception_review!) { false }

        assert_raises(StandardError) do
          referral.approve_exception_review!(rationale: "Remote transport delay", approved_by: "pr_exc_state_001")
        end

        row = PrcReferral.find(referral.id)
        assert_nil row.exception_approved
        assert_nil row.exception_reviewed_at
        assert_nil row.exception_reviewed_by_identifier
        assert_equal "exception_review", row.status
      end
    end

    # -- 9. approve_exception_review! return value ----------------------------

    test "approve_exception_review! returns true from exception_review and from eligibility_review" do
      in_tenant do
        in_review = build_referral(status: "exception_review")
        in_eligibility = build_referral

        assert_equal true,
          in_review.approve_exception_review!(rationale: "Remote transport delay", approved_by: "pr_exc_state_001"),
          "from exception_review"
        assert_equal true,
          in_eligibility.approve_exception_review!(rationale: "Remote transport delay", approved_by: "pr_exc_state_001"),
          "from eligibility_review"
      end
    end

    # -- 10. No anonymous approval --------------------------------------------

    test "approve_exception_review! refuses a nil or blank approver and records nothing" do
      in_tenant do
        [ nil, "  " ].each do |approver|
          %w[eligibility_review exception_review].each do |status|
            referral = build_referral(status: status)

            assert_raises(ArgumentError, "approved_by=#{approver.inspect} in #{status} must be refused") do
              referral.approve_exception_review!(rationale: "Remote transport delay", approved_by: approver)
            end

            row = PrcReferral.find(referral.id)
            assert_nil row.exception_approved
            assert_nil row.exception_reviewed_at
            assert_nil row.exception_reviewed_by_identifier
            assert_nil row.exception_rationale_token
            assert_equal status, row.status
          end
        end
      end
    end
  end
end
