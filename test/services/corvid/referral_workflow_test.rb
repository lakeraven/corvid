# frozen_string_literal: true

require "test_helper"

module Corvid
  class ReferralWorkflowTest < ActiveSupport::TestCase
    TENANT = "tnt_wf"
    FACILITY = "fac_wf"
    PATIENT = "pt-wf-001"

    setup do
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
    end

    # -- constructor ---------------------------------------------------------

    test "new raises ArgumentError when referral is nil" do
      assert_raises(ArgumentError) { ReferralWorkflow.new(nil) }
    end

    test "new raises ArgumentError when referral is not a PrcReferral" do
      with_tenant(TENANT) do
        kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
        assert_raises(ArgumentError) { ReferralWorkflow.new(kase) }
      end
    end

    # -- EVENTS ----------------------------------------------------------------

    test "EVENTS is frozen and matches PrcReferral AASM event names" do
      expected = PrcReferral.aasm.events.map(&:name)
      assert ReferralWorkflow::EVENTS.frozen?
      assert_equal expected.sort, ReferralWorkflow::EVENTS.map(&:to_sym).sort
    end

    # -- fire! validation ------------------------------------------------------

    test "fire! raises ArgumentError for unknown event names and does not persist changes" do
      with_tenant(TENANT) do
        referral = create_referral_record
        workflow = ReferralWorkflow.new(referral)
        status_before = referral.reload.status

        %i[approve destroy may_authorize].each do |bad_event|
          assert_raises(ArgumentError) { workflow.fire!(bad_event) }
          assert_equal status_before, referral.reload.status
        end

        assert_raises(ArgumentError) { workflow.fire!("destroy") }
        assert_equal status_before, referral.reload.status

        assert_raises(ArgumentError) { workflow.fire!(nil) }
        assert_equal status_before, referral.reload.status
      end
    end

    test "can_fire? raises ArgumentError for unknown event names" do
      with_tenant(TENANT) do
        workflow = ReferralWorkflow.new(create_referral_record)
        assert_raises(ArgumentError) { workflow.can_fire?(:approve) }
        assert_raises(ArgumentError) { workflow.can_fire?(:may_authorize) }
        assert_raises(ArgumentError) { workflow.can_fire?(nil) }
      end
    end

    test "fire! and can_fire? ArgumentError omits record inspect when referral passed as event" do
      with_tenant(TENANT) do
        referral = create_referral_record
        referral_identifier = referral.referral_identifier
        workflow = ReferralWorkflow.new(referral)

        %i[fire! can_fire?].each do |method|
          error = assert_raises(ArgumentError) { workflow.public_send(method, referral) }
          message = error.message
          refute_includes message, referral_identifier
          refute_includes message, "#<Corvid::PrcReferral"
          assert_includes message, "Corvid::PrcReferral"
        end

        destroy_error = assert_raises(ArgumentError) { workflow.fire!(:destroy) }
        assert_includes destroy_error.message, "destroy"
      end
    end

    # -- characterization: submit --------------------------------------------

    test "fire! submit from draft transitions to submitted" do
      with_tenant(TENANT) do
        referral = create_referral_record
        workflow = ReferralWorkflow.new(referral)

        assert workflow.fire!(:submit)
        assert_equal "submitted", referral.reload.status
      end
    end

    test "fire! submit from submitted raises and leaves status submitted" do
      with_tenant(TENANT) do
        referral = create_referral_record
        referral.submit!
        workflow = ReferralWorkflow.new(referral)

        assert_raises(AASM::InvalidTransition) { workflow.fire!(:submit) }
        assert_equal "submitted", referral.reload.status
      end
    end

    test "fire! submit accepts string event name" do
      with_tenant(TENANT) do
        referral = create_referral_record
        workflow = ReferralWorkflow.new(referral)

        assert workflow.fire!("submit")
        assert_equal "submitted", referral.reload.status
      end
    end

    # -- characterization: request_management_approval -----------------------

    test "fire! request_management_approval refused when checklist incomplete" do
      with_tenant(TENANT) do
        referral = create_referral_record
        referral.submit!
        referral.begin_eligibility_review!
        workflow = ReferralWorkflow.new(referral)

        assert_raises(AASM::InvalidTransition) { workflow.fire!(:request_management_approval) }
        assert_equal "eligibility_review", referral.reload.status
      end
    end

    # -- characterization: approve_management (dual control) ---------------

    test "fire! approve_management refused when approver equals submitter" do
      with_tenant(TENANT) do
        referral = referral_in_management_approval
        referral.update!(submitted_by_identifier: "usr_dual_wf")
        referral.pending_approval_by = "usr_dual_wf"
        workflow = ReferralWorkflow.new(referral)

        assert_raises(AASM::InvalidTransition) { workflow.fire!(:approve_management) }
        assert_equal "management_approval", referral.reload.status
      end
    end

    # -- characterization: verify_alternate_resources ------------------------

    test "fire! verify_alternate_resources refused with no alternate resource checks" do
      with_tenant(TENANT) do
        referral = referral_in_alternate_resource_review
        workflow = ReferralWorkflow.new(referral)

        assert_raises(AASM::InvalidTransition) { workflow.fire!(:verify_alternate_resources) }
        assert_equal "alternate_resource_review", referral.reload.status
      end
    end

    # -- characterization: authorize -----------------------------------------

    test "fire! authorize refused from priority_assignment when alternate resources not exhausted" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment
        referral.alternate_resource_checks.find_by!(resource_type: "medicaid").update!(status: "enrolled")
        refute referral.alternate_resources_exhausted?
        workflow = ReferralWorkflow.new(referral)

        assert_raises(AASM::InvalidTransition) { workflow.fire!(:authorize) }
        assert_equal "priority_assignment", referral.reload.status
      end
    end

    test "fire! authorize allowed from priority_assignment when all alternate resources determined unavailable" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment
        create_all_determined_checks(referral)
        workflow = ReferralWorkflow.new(referral)

        assert workflow.fire!(:authorize)
        assert_equal "authorized", referral.reload.status
      end
    end

    # -- characterization: complete_priority_assignment ----------------------

    test "fire! complete_priority_assignment routes to committee_review when flagged for review" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment
        create_all_determined_checks(referral)
        referral.update!(medical_priority: 2, flagged_for_review: true)
        workflow = ReferralWorkflow.new(referral)

        assert workflow.fire!(:complete_priority_assignment)
        assert_equal "committee_review", referral.reload.status
      end
    end

    test "fire! complete_priority_assignment routes to committee_review when adapter estimated cost at threshold" do
      with_tenant(TENANT) do
        referral = create_referral_record(estimated_cost: 50_000)
        referral.submit!
        referral.begin_eligibility_review!
        complete_non_approval_checklist!(referral)
        referral.request_management_approval!
        referral.pending_approval_by = "mgr_wf_other"
        referral.approve_management!
        seed_adapter(referral)
        create_all_determined_checks(referral)
        assert referral.verify_alternate_resources!
        assert_equal "priority_assignment", referral.status
        referral.update!(medical_priority: 2, flagged_for_review: false)
        workflow = ReferralWorkflow.new(referral)

        assert workflow.fire!(:complete_priority_assignment)
        assert_equal "committee_review", referral.reload.status
      end
    end

    test "fire! complete_priority_assignment routes to authorized when committee not required and resources exhausted" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment
        create_all_determined_checks(referral)
        referral.update!(estimated_cost: 100, medical_priority: 2, flagged_for_review: false)
        workflow = ReferralWorkflow.new(referral)

        assert workflow.fire!(:complete_priority_assignment)
        assert_equal "authorized", referral.reload.status
      end
    end

    # -- characterization: committee outcomes ----------------------------------

    test "fire! mark_denied from committee_review transitions to denied" do
      with_tenant(TENANT) do
        referral = referral_in_committee_review
        workflow = ReferralWorkflow.new(referral)

        assert workflow.fire!(:mark_denied)
        assert_equal "denied", referral.reload.status
      end
    end

    test "fire! mark_deferred from committee_review transitions to deferred" do
      with_tenant(TENANT) do
        referral = referral_in_committee_review
        workflow = ReferralWorkflow.new(referral)

        assert workflow.fire!(:mark_deferred)
        assert_equal "deferred", referral.reload.status
      end
    end

    # -- characterization: cancel and return ---------------------------------

    test "fire! cancel from authorized raises" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment
        create_all_determined_checks(referral)
        referral.update!(estimated_cost: 100, medical_priority: 2, flagged_for_review: false)
        assert referral.complete_priority_assignment!
        assert_equal "authorized", referral.status

        workflow = ReferralWorkflow.new(referral)
        assert_raises(AASM::InvalidTransition) { workflow.fire!(:cancel) }
        assert_equal "authorized", referral.reload.status
      end
    end

    test "fire! return_to_eligibility_review from alternate_resource_review transitions to eligibility_review" do
      with_tenant(TENANT) do
        referral = referral_in_alternate_resource_review
        workflow = ReferralWorkflow.new(referral)

        assert workflow.fire!(:return_to_eligibility_review)
        assert_equal "eligibility_review", referral.reload.status
      end
    end

    # -- can_fire? mirrors may_? -----------------------------------------------

    test "can_fire? returns may_? answer for known events" do
      with_tenant(TENANT) do
        referral = create_referral_record
        workflow = ReferralWorkflow.new(referral)

        assert_equal referral.may_submit?, workflow.can_fire?(:submit)
        refute workflow.can_fire?(:authorize)
      end
    end

    private

    def create_referral_record(**attrs)
      kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
      PrcReferral.create!(
        {
          case: kase,
          referral_identifier: "rf_#{SecureRandom.hex(4)}",
          facility_identifier: FACILITY,
          estimated_cost: 5_000
        }.merge(attrs)
      )
    end

    def seed_adapter(referral)
      Corvid.adapter.add_referral(
        referral.referral_identifier,
        patient_identifier: PATIENT,
        status: "pending",
        estimated_cost: referral.estimated_cost || 5_000,
        emergent: false,
        urgent: false,
        chs_approval_status: "P",
        service_requested: "TEST"
      )
    end

    def complete_non_approval_checklist!(referral)
      checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
        tenant_identifier: referral.tenant_identifier,
        facility_identifier: referral.facility_identifier
      )

      checklist.verify_item!(:application_complete, by: "clerk_wf")
      checklist.verify_item!(:identity_verified, source: "manual")
      checklist.verify_item!(:insurance_verified, source: "manual")
      checklist.verify_item!(:residency_verified, source: "manual")
      checklist.verify_item!(:enrollment_verified, source: "manual")
      checklist.verify_item!(:clinical_necessity_documented, source: "manual")
    end

    def referral_in_management_approval
      referral = create_referral_record
      referral.submit!
      referral.begin_eligibility_review!
      complete_non_approval_checklist!(referral)
      referral.request_management_approval!
      assert_equal "management_approval", referral.status
      referral
    end

    def referral_in_alternate_resource_review
      referral = referral_in_management_approval
      referral.pending_approval_by = "mgr_wf_other"
      referral.approve_management!
      assert_equal "alternate_resource_review", referral.status
      seed_adapter(referral)
      referral
    end

    def referral_in_priority_assignment
      referral = referral_in_alternate_resource_review
      create_all_determined_checks(referral)
      assert referral.verify_alternate_resources!
      assert_equal "priority_assignment", referral.status
      referral
    end

    def referral_in_committee_review
      referral = referral_in_priority_assignment
      create_all_determined_checks(referral)
      referral.update!(flagged_for_review: true)
      assert referral.complete_priority_assignment!
      assert_equal "committee_review", referral.status
      referral
    end

    def create_all_determined_checks(referral, status_overrides = {})
      AlternateResourceCheck::RESOURCE_TYPES.each do |type|
        check = referral.alternate_resource_checks.find_or_initialize_by(resource_type: type)
        check.status = status_overrides.fetch(type, "not_enrolled")
        check.save!
        stamp_alternate_resource_check_current!(check) unless check.not_checked? || check.checking?
      end
      referral.alternate_resource_checks.reload
    end
  end
end
