# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

module Corvid
  class ReferralWorkflowRoutingTest < ActiveSupport::TestCase
    TENANT = "tnt_wf"
    FACILITY = "fac_wf"
    PATIENT = "pt-wf-001"

    setup do
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
    end

    test "AuthorizationWizard submit! routes submit through ReferralWorkflow" do
      with_tenant(TENANT) do
        with_workflow_fire_recording do |fire_calls|
          wizard = AuthorizationWizard.new(
            patient_identifier: PATIENT,
            facility_identifier: FACILITY
          )
          wizard.data.merge!(
            service_requested: "Workflow Routing Test",
            reason_for_referral: "TEST REASON",
            medical_priority: 2,
            estimated_cost: 5_000
          )

          result = wizard.submit!

          assert result[:success], result.inspect
          referral = result[:referral]
          assert_equal "submitted", referral.reload.status
          assert_equal [ :submit ], fire_calls
        end
      end
    end

    test "PriorAuthorizationApiService submit_from_claim routes submit through ReferralWorkflow" do
      with_tenant(TENANT) do
        Corvid::TenantContext.current_facility_identifier = FACILITY
        claim = {
          resourceType: "Claim",
          status: "active",
          use: "preauthorization",
          patient: { reference: "Patient/#{PATIENT}" },
          provider: { reference: "Practitioner/pr-wf-routing" },
          total: { value: 2500, currency: "USD" },
          item: [ { productOrService: "MRI" } ]
        }

        with_workflow_fire_recording do |fire_calls|
          PriorAuthorizationApiService.submit_from_claim(claim)

          referral = PrcReferral.order(created_at: :desc).first
          assert_equal "submitted", referral.status
          assert_equal [ :submit ], fire_calls
        end
      ensure
        Corvid::TenantContext.reset!
      end
    end

    test "CommitteeReview apply_to_referral! routes mark_denied through ReferralWorkflow" do
      with_tenant(TENANT) do
        referral = referral_in_committee_review
        review = CommitteeReview.create!(
          prc_referral: referral,
          committee_date: Date.current,
          decision: "denied",
          rationale_token: "rt_wf_denied",
          appeal_instructions_token: "ai_wf_denied",
          facility_identifier: FACILITY,
          reviewer_identifier: "rv_wf"
        )

        with_workflow_fire_recording do |fire_calls|
          review.apply_to_referral!

          assert_equal "denied", referral.reload.status
          assert_equal [ :mark_denied ], fire_calls
        end
      end
    end

    test "CommitteeReview apply_to_referral! routes mark_deferred through ReferralWorkflow" do
      with_tenant(TENANT) do
        referral = referral_in_committee_review
        review = CommitteeReview.create!(
          prc_referral: referral,
          committee_date: Date.current,
          decision: "deferred",
          rationale_token: "rt_wf_deferred",
          facility_identifier: FACILITY,
          reviewer_identifier: "rv_wf"
        )

        with_workflow_fire_recording do |fire_calls|
          review.apply_to_referral!

          assert_equal "deferred", referral.reload.status
          assert_equal [ :mark_deferred ], fire_calls
        end
      end
    end

    test "CommitteeReview apply_to_referral! routes authorize through ReferralWorkflow when exhausted" do
      with_tenant(TENANT) do
        referral = referral_in_committee_review
        review = CommitteeReview.create!(
          prc_referral: referral,
          committee_date: Date.current,
          decision: "approved",
          approved_amount: 50_000,
          facility_identifier: FACILITY,
          reviewer_identifier: "rv_wf"
        )

        with_workflow_fire_recording do |fire_calls|
          review.apply_to_referral!

          assert_equal "authorized", referral.reload.status
          assert_equal [ :authorize ], fire_calls
        end
      end
    end

    test "CommitteeReview apply_to_referral! blocked path does not call fire! authorize before raising" do
      with_tenant(TENANT) do
        referral = referral_in_committee_review
        review = CommitteeReview.create!(
          prc_referral: referral,
          committee_date: Date.current,
          decision: "approved",
          approved_amount: 50_000,
          facility_identifier: FACILITY,
          reviewer_identifier: "rv_wf"
        )

        referral.alternate_resource_checks.find_by!(resource_type: "medicare_a").update!(status: "enrolled")
        expected_blockers = referral.authorization_blockers
        assert expected_blockers.any?

        with_workflow_fire_recording do |fire_calls|
          error = assert_raises(AuthorizationBlockedError) { review.apply_to_referral! }

          assert_equal expected_blockers, error.blockers
          assert_equal "committee_review", referral.reload.status
          refute_includes fire_calls, :authorize
        end
      end
    end

    test "PrcReferral deny_exception_review! routes mark_denied through ReferralWorkflow from exception_review" do
      with_tenant(TENANT) do
        referral = referral_in_exception_review

        with_workflow_fire_recording do |fire_calls|
          referral.deny_exception_review!(
            rationale: "Synthetic rationale",
            denied_by: "usr_wf_reviewer"
          )

          assert_equal "denied", referral.reload.status
          assert_equal [ :mark_denied ], fire_calls
        end
      end
    end

    test "PrcReferral deny_exception_review! does not route mark_denied when transition not allowed" do
      with_tenant(TENANT) do
        referral = create_referral_record
        assert_equal "draft", referral.status

        with_workflow_fire_recording do |fire_calls|
          referral.deny_exception_review!(
            rationale: "Synthetic rationale",
            denied_by: "usr_wf_reviewer"
          )

          referral.reload
          assert_equal "draft", referral.status
          refute referral.exception_approved?
          assert referral.exception_rationale_token.present?
          assert_not_nil referral.exception_reviewed_at
          assert_equal "usr_wf_reviewer", referral.exception_reviewed_by_identifier
          assert_empty fire_calls
        end
      end
    end

    test "eligibility checklist change after management approval routes return_to_eligibility_review" do
      with_tenant(TENANT) do
        referral = referral_in_alternate_resource_review
        checklist = referral.eligibility_checklist
        assert checklist.management_approved?

        with_workflow_fire_recording do |fire_calls|
          checklist.unverify_item!(:enrollment_verified)

          assert_equal "eligibility_review", referral.reload.status
          refute checklist.reload.management_approved?
          assert_equal [ :return_to_eligibility_review ], fire_calls
        end
      end
    end

    private

    def with_workflow_fire_recording
      fire_calls = []
      original_new = ReferralWorkflow.singleton_class.instance_method(:new)
      ReferralWorkflow.singleton_class.define_method(:new) do |referral|
        workflow = original_new.bind_call(self, referral)
        workflow.define_singleton_method(:fire!) do |event|
          fire_calls << event.to_sym
          ReferralWorkflow.instance_method(:fire!).bind(workflow).call(event)
        end
        workflow
      end

      yield fire_calls
    ensure
      ReferralWorkflow.singleton_class.define_method(:new, original_new)
    end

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

    def referral_in_committee_review
      referral = referral_in_alternate_resource_review
      create_all_determined_checks(referral)
      assert referral.verify_alternate_resources!
      referral.update!(flagged_for_review: true)
      assert referral.complete_priority_assignment!
      assert_equal "committee_review", referral.status
      referral
    end

    def referral_in_exception_review
      referral = create_referral_record(
        emergency_flag: true,
        notification_date: 100.hours.ago,
        status: "exception_review"
      )
      referral.document_late_notification!(
        reason: "Synthetic late notification reason",
        documented_by: "usr_wf_documenter"
      )
      assert_equal "exception_review", referral.reload.status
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
