# frozen_string_literal: true

require "test_helper"

module Corvid
  # Issue 237 follow-up: a blank or whitespace-only approver counts as no
  # approver, so dual control refuses the transition and never records
  # management approval with an empty approver.
  class PrcReferralBlankApproverTest < ActiveSupport::TestCase
    TENANT = "tnt_blank_appr"
    FACILITY = "fac_blank_appr"
    PATIENT = "pt-blank-appr-001"
    SUBMITTER = "usr_sub_blank"
    BLANK_APPROVERS = {
      "empty" => "", "spaces" => "   ", "tab_newline" => "\t\n",
      "nbsp" => "\u00A0",
      "ideographic_space" => "\u3000",
      "zero_width_space" => "\u200B",
      "mixed_unicode_blank" => " \u00A0\u200D\uFEFF\u2060\u200C\t"
    }.freeze
    # Set but not a String: never a valid approver.
    NON_STRING_APPROVERS = {
      "false" => false, "empty_array" => [], "empty_hash" => {}, "integer" => 42
    }.freeze
    INVALID_APPROVERS = BLANK_APPROVERS.merge(NON_STRING_APPROVERS).freeze

    setup do
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
    end

    INVALID_APPROVERS.each do |label, blank|
      test "fire! approve_management refuses a #{label} approver when a submitter is recorded" do
        with_tenant(TENANT) do
          referral = referral_in_management_approval(submitted_by_identifier: SUBMITTER)
          referral.pending_approval_by = blank

          assert_raises(AASM::InvalidTransition) do
            ReferralWorkflow.new(referral).fire!(:approve_management)
          end
          assert_no_approval_recorded(referral)
        end
      end

      test "approve_management! refuses a #{label} approver when no submitter is recorded" do
        with_tenant(TENANT) do
          referral = referral_in_management_approval(submitted_by_identifier: nil)
          referral.pending_approval_by = blank

          assert_raises(AASM::InvalidTransition) { referral.approve_management! }
          assert_no_approval_recorded(referral)
        end
      end

      test "approve_management is not offered for a #{label} approver" do
        with_tenant(TENANT) do
          [ SUBMITTER, nil ].each do |submitter|
            referral = referral_in_management_approval(submitted_by_identifier: submitter)
            referral.pending_approval_by = blank

            refute referral.may_approve_management?, "may_approve_management? with submitter #{submitter.inspect}"
            refute ReferralWorkflow.new(referral).can_fire?(:approve_management),
              "can_fire?(:approve_management) with submitter #{submitter.inspect}"
          end
        end
      end

      test "verify_item! management_approved rejects a #{label} by:" do
        with_tenant(TENANT) do
          referral = referral_in_management_approval(submitted_by_identifier: SUBMITTER)

          assert_raises(ArgumentError) do
            referral.eligibility_checklist.verify_item!(:management_approved, by: blank)
          end
          assert_no_approval_recorded(referral)
        end
      end
    end

    test "fire! approve_management refuses an approver that is the submitter padded with whitespace" do
      with_tenant(TENANT) do
        referral = referral_in_management_approval(submitted_by_identifier: SUBMITTER)
        referral.pending_approval_by = "  #{SUBMITTER}  "

        assert_raises(AASM::InvalidTransition) do
          ReferralWorkflow.new(referral).fire!(:approve_management)
        end
        assert_no_approval_recorded(referral)
      end
    end

    {
      "submitter_plus_nbsp" => "#{SUBMITTER}\u00A0",
      "zero_width_space_plus_submitter" => "\u200B#{SUBMITTER}",
      "submitter_ideographic_padded" => "\u3000#{SUBMITTER}\u3000"
    }.each do |label, approver|
      test "fire! approve_management refuses #{label} as the approver (dual control on normalised form)" do
        with_tenant(TENANT) do
          referral = referral_in_management_approval(submitted_by_identifier: SUBMITTER)
          referral.pending_approval_by = approver

          assert_raises(AASM::InvalidTransition) do
            ReferralWorkflow.new(referral).fire!(:approve_management)
          end
          assert_no_approval_recorded(referral)
        end
      end
    end

    test "fire! approve_management refuses when the recorded submitter carries a trailing NBSP" do
      with_tenant(TENANT) do
        referral = referral_in_management_approval(submitted_by_identifier: "#{SUBMITTER}\u00A0")
        referral.pending_approval_by = SUBMITTER

        assert_raises(AASM::InvalidTransition) do
          ReferralWorkflow.new(referral).fire!(:approve_management)
        end
        assert_no_approval_recorded(referral)
      end
    end

    # -- characterization ------------------------------------------------------

    test "approve_management is offered before the approver is set but firing without one raises" do
      with_tenant(TENANT) do
        referral = referral_in_management_approval(submitted_by_identifier: SUBMITTER)

        assert_nil referral.pending_approval_by
        assert referral.may_approve_management?
        assert_raises(StandardError) { referral.approve_management! }
        assert_no_approval_recorded(referral)
      end
    end

    test "fire! approve_management records a distinct approver" do
      with_tenant(TENANT) do
        referral = referral_in_management_approval(submitted_by_identifier: SUBMITTER)
        referral.pending_approval_by = "mgr_blank_ok"

        assert ReferralWorkflow.new(referral).fire!(:approve_management)
        assert_equal "alternate_resource_review", referral.reload.status
        checklist = referral.eligibility_checklist.reload
        assert checklist.management_approved
        assert_equal "mgr_blank_ok", checklist.management_approved_by_identifier
      end
    end

    private

    def assert_no_approval_recorded(referral)
      referral.reload
      assert_equal "management_approval", referral.status
      checklist = EligibilityChecklist.find(referral.eligibility_checklist.id)
      refute checklist.management_approved, "management_approved should not be recorded"
      assert_nil checklist.management_approved_by_identifier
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

    def complete_non_approval_checklist!(referral)
      checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
        tenant_identifier: referral.tenant_identifier,
        facility_identifier: referral.facility_identifier
      )

      checklist.verify_item!(:application_complete, by: "clerk_blank")
      checklist.verify_item!(:identity_verified, source: "manual")
      checklist.verify_item!(:insurance_verified, source: "manual")
      checklist.verify_item!(:residency_verified, source: "manual")
      checklist.verify_item!(:enrollment_verified, source: "manual")
      checklist.verify_item!(:clinical_necessity_documented, source: "manual")
    end

    def referral_in_management_approval(**attrs)
      referral = create_referral_record(**attrs)
      referral.submit!
      referral.begin_eligibility_review!
      complete_non_approval_checklist!(referral)
      referral.request_management_approval!
      assert_equal "management_approval", referral.status
      referral
    end
  end
end
