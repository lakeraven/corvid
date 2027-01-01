# frozen_string_literal: true

require "test_helper"

# Issue #237: re-verification writes in AASM before-callbacks must persist even when
# whiny_transitions refuses the event and rolls back the state transition.
module Corvid
  class PrcReferralReverificationPersistenceOnRefusedTransitionTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    TENANT = "tnt_rev_persist"
    FACILITY = "fac_rev_persist"
    PATIENT = "pt_rev_persist_237"
    ENROLLED_BLOCKER = "medicaid: enrolled (coordination of benefits not complete)"

    setup do
      @created_referral_ids = []
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
    end

    teardown do
      delete_created_fixture_rows!
    end

    test "verify_alternate_resources! refusal persists re-verified payer evidence" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
          referral = referral_in_alternate_resource_review!
          create_all_determined_checks(referral)
          medicaid = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
          medicaid.update!(checked_at: 31.days.ago)
          stub_reverify_medicaid_enrolled!

          assert_raises(AASM::InvalidTransition) { referral.verify_alternate_resources! }

          referral.reload
          assert_equal "alternate_resource_review", referral.status
          medicaid = AlternateResourceCheck.find(medicaid.id)
          assert_equal "enrolled", medicaid.status
          assert_equal Time.current, medicaid.checked_at
          assert_includes referral.authorization_blockers, ENROLLED_BLOCKER
        end
      end
    end

    test "authorize! refusal from priority_assignment persists re-verified payer evidence" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
          referral = referral_in_alternate_resource_review!
          create_all_determined_checks(referral)
          assert referral.verify_alternate_resources!
          referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
          record_priority_review!(referral)
          assert_equal "priority_assignment", referral.status

          medicaid = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
          medicaid.update!(checked_at: 31.days.ago)
          stub_reverify_medicaid_enrolled!

          assert_raises(AASM::InvalidTransition) { referral.authorize! }

          referral.reload
          assert_equal "priority_assignment", referral.status
          medicaid = AlternateResourceCheck.find(medicaid.id)
          assert_equal "enrolled", medicaid.status
          assert_equal Time.current, medicaid.checked_at
          assert_includes referral.authorization_blockers, ENROLLED_BLOCKER
        end
      end
    end

    test "complete_priority_assignment! refusal from priority_assignment persists re-verified payer evidence" do
      with_tenant(TENANT) do
        travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
          referral = referral_in_alternate_resource_review!
          create_all_determined_checks(referral)
          assert referral.verify_alternate_resources!
          referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
          record_priority_review!(referral)
          assert_equal "priority_assignment", referral.status

          medicaid = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
          medicaid.update!(checked_at: 31.days.ago)
          stub_reverify_medicaid_enrolled!

          assert_raises(AASM::InvalidTransition) { referral.complete_priority_assignment! }

          referral.reload
          assert_equal "priority_assignment", referral.status
          medicaid = AlternateResourceCheck.find(medicaid.id)
          assert_equal "enrolled", medicaid.status
          assert_equal Time.current, medicaid.checked_at
          assert_includes referral.authorization_blockers, ENROLLED_BLOCKER
        end
      end
    end

    private

    def stub_reverify_medicaid_enrolled!
      Corvid.adapter.define_singleton_method(:verify_eligibility) do |_pid, resource_type|
        raise "unexpected resource #{resource_type}" unless resource_type == "medicaid"

        { eligible: true, policy_token: "pol_rev_persist_237" }
      end
    end

    def delete_created_fixture_rows!
      ids = @created_referral_ids
      return if ids.blank?

      CommitteeReview.unscoped.where(prc_referral_id: ids).delete_all
      AlternateResourceCheck.unscoped.where(prc_referral_id: ids).delete_all
      EligibilityChecklist.unscoped.where(prc_referral_id: ids).delete_all
      case_ids = PrcReferral.unscoped.where(id: ids).pluck(:case_id)
      PrcReferral.unscoped.where(id: ids).delete_all
      Case.unscoped.where(id: case_ids).delete_all
      @created_referral_ids = []
    end

    def create_referral_record
      kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
      referral = PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_rev_#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        estimated_cost: 5_000
      )
      @created_referral_ids << referral.id
      referral
    end

    def referral_in_alternate_resource_review!
      referral = create_referral_record
      seed_adapter(referral)
      referral.submit!
      referral.begin_eligibility_review!
      complete_non_approval_checklist!(referral)
      referral.request_management_approval!
      referral.pending_approval_by = "mgr_rev_237"
      referral.approve_management!
      assert_equal "alternate_resource_review", referral.status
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

    def seed_adapter(referral)
      Corvid.adapter.add_referral(
        referral.referral_identifier,
        patient_identifier: PATIENT,
        status: "pending",
        estimated_cost: referral.estimated_cost || 5_000,
        service_requested: "TEST"
      )
    end

    def complete_non_approval_checklist!(referral)
      checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
        tenant_identifier: referral.tenant_identifier,
        facility_identifier: referral.facility_identifier
      )
      checklist.verify_item!(:application_complete, by: "clerk_rev_237")
      checklist.verify_item!(:identity_verified, source: "manual")
      checklist.verify_item!(:insurance_verified, source: "manual")
      checklist.verify_item!(:residency_verified, source: "manual")
      checklist.verify_item!(:enrollment_verified, source: "manual")
      checklist.verify_item!(:clinical_necessity_documented, source: "manual")
    end
  end
end
