# frozen_string_literal: true

require "test_helper"
require_relative "../../support/decision_clock_test_helpers"
require_relative "../../support/prc_referral_workflow_steps"
require_relative "../../support/fixture_row_cleanup"
require_relative "../../support/db_constraint_helpers"

# Issue #1238: submitted_at / decided_at on PRC referrals (columns + AASM stamping).
module Corvid
  class PrcReferralDecisionClockTimestampsTest < ActiveSupport::TestCase
    include DecisionClockTestHelpers
    include PrcReferralWorkflowSteps
    include FixtureRowCleanup
    include DbConstraintHelpers

    self.use_transactional_tests = false

    TENANT = "tnt_dc_ts"
    FACILITY = "fac_dc_ts"
    PATIENT = "pt_dc_ts"

    setup do
      @created_referral_ids = []
    end

    teardown do
      delete_created_fixture_rows!
    end

    test "failed submit! on invalid record does not persist submitted_at" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        original_identifier = referral.referral_identifier
        referral.referral_identifier = ""
        travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) do
          refute referral.submit!
        end
        assert_nil PrcReferral.unscoped.find(referral.id).submitted_at
        referral.referral_identifier = original_identifier
        travel_to(denver_local_time(2001, 4, 7, 10, 0, 0)) do
          referral.save!
        end
        referral.reload
        assert_equal "draft", referral.status
        assert_nil referral.submitted_at
      end
    end

    test "failed mark_denied! on invalid record does not persist decided_at after valid save" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        original_identifier = referral.referral_identifier
        referral.referral_identifier = ""
        travel_to(denver_local_time(2001, 4, 26, 9, 0, 0)) do
          refute referral.mark_denied!
        end
        assert_nil PrcReferral.unscoped.find(referral.id).decided_at
        referral.referral_identifier = original_identifier
        travel_to(denver_local_time(2001, 4, 27, 9, 0, 0)) do
          referral.save!
        end
        referral.reload
        assert_equal "eligibility_review", referral.status
        assert_nil referral.decided_at
      end
    end

    test "submit! sets submitted_at" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        freeze = denver_local_time(2001, 4, 6, 10, 0, 0)
        travel_to freeze do
          referral.submit!
        end
        referral.reload
        refute_nil referral.submitted_at
        assert_in_delta freeze.to_f, referral.submitted_at.to_f, 2.0
        assert_nil referral.decided_at
      end
    end

    test "mark_denied! sets decided_at" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        freeze = denver_local_time(2001, 4, 26, 9, 0, 0)
        travel_to freeze do
          referral.mark_denied!
        end
        referral.reload
        refute_nil referral.decided_at
        assert_in_delta freeze.to_f, referral.decided_at.to_f, 2.0
      end
    end

    test "non-bang mark_denied followed by save! sets decided_at" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        freeze = denver_local_time(2001, 5, 2, 14, 0, 0)
        travel_to freeze do
          assert referral.mark_denied
          referral.save!
        end
        refute_nil referral.reload.decided_at
      end
    end

    test "mark_deferred! sets decided_at" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_for_deferral!
        @created_referral_ids << referral.id
        freeze = denver_local_time(2001, 4, 18, 11, 0, 0)
        travel_to freeze do
          referral.mark_deferred!
        end
        refute_nil referral.reload.decided_at
      end
    end

    test "authorize! sets decided_at" do
      with_tenant(TENANT) do
        referral = referral_ready_to_authorize!
        @created_referral_ids << referral.id
        freeze = denver_local_time(2001, 4, 20, 16, 0, 0)
        travel_to freeze do
          referral.authorize!
        end
        refute_nil referral.reload.decided_at
      end
    end

    test "complete_priority_assignment! to authorized sets decided_at" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_for_deferral!
        @created_referral_ids << referral.id
        record_priority_review!(referral)
        freeze = denver_local_time(2001, 4, 12, 8, 0, 0)
        travel_to freeze do
          assert referral.complete_priority_assignment!
          assert referral.authorized?
        end
        refute_nil referral.reload.decided_at
      end
    end

    test "decided_at is not overwritten once set" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        first = denver_local_time(2001, 4, 10, 10, 0, 0)
        travel_to first do
          referral.mark_denied!
        end
        original = referral.reload.decided_at
        travel_to(denver_local_time(2001, 4, 15, 10, 0, 0)) do
          referral.save!
        end
        assert_equal original, referral.reload.decided_at
      end
    end

    test "cancel! does not set decided_at" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        referral.submit!
        travel_to(denver_local_time(2001, 4, 8, 12, 0, 0)) do
          referral.cancel!
        end
        referral.reload
        assert_equal "cancelled", referral.status
        assert_nil referral.decided_at
      end
    end

    test "plain update! to authorized does not set submitted_at or decided_at" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        travel_to(denver_local_time(2001, 3, 5, 12, 0, 0)) do
          referral.update!(status: "authorized")
        end
        referral.reload
        assert_equal "authorized", referral.status
        assert_nil referral.submitted_at
        assert_nil referral.decided_at
      end
    end

    test "rolled-back authorize does not leave decided_at on a later unrelated save" do
      with_tenant(TENANT) do
        referral = referral_ready_to_authorize!
        @created_referral_ids << referral.id
        ActiveRecord::Base.transaction do
          PrcReferral.transaction(requires_new: true) do
            travel_to(denver_local_time(2001, 4, 9, 12, 0, 0)) do
              assert referral.authorize!
            end
            raise ActiveRecord::Rollback
          end
        end
        refute PrcReferral.find(referral.id).authorized?
        referral.reload
        assert_nil referral.decided_at
        travel_to(denver_local_time(2001, 4, 10, 12, 0, 0)) do
          referral.save!
        end
        assert_nil referral.reload.decided_at
      end
    end

    test "rolled-back authorize! then save without reload stamps decided_at at save time" do
      with_tenant(TENANT) do
        referral = referral_ready_to_authorize!
        @created_referral_ids << referral.id
        travel_to(denver_local_time(2001, 4, 9, 12, 0, 0)) do
          ActiveRecord::Base.transaction do
            PrcReferral.transaction(requires_new: true) do
              assert referral.authorize!
              raise ActiveRecord::Rollback
            end
          end
        end
        refute PrcReferral.find(referral.id).authorized?
        assert_nil PrcReferral.unscoped.find(referral.id).decided_at
        save_at = denver_local_time(2001, 4, 10, 14, 0, 0)
        travel_to(save_at) do
          referral.save!
        end
        referral.reload
        assert referral.authorized?
        refute_nil referral.decided_at
        assert_in_delta save_at.to_f, referral.decided_at.to_f, 2.0
      end
    end

    test "rolled-back submit! then save without reload stamps submitted_at at save time" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        travel_to(denver_local_time(2001, 4, 6, 9, 0, 0)) do
          ActiveRecord::Base.transaction do
            PrcReferral.transaction(requires_new: true) do
              assert referral.submit!
              raise ActiveRecord::Rollback
            end
          end
        end
        refute_equal "submitted", PrcReferral.find(referral.id).status
        assert_nil PrcReferral.unscoped.find(referral.id).submitted_at
        save_at = denver_local_time(2001, 4, 7, 11, 0, 0)
        travel_to(save_at) do
          referral.save!
        end
        referral.reload
        assert_equal "submitted", referral.status
        refute_nil referral.submitted_at
        assert_in_delta save_at.to_f, referral.submitted_at.to_f, 2.0
      end
    end

    test "status rewrite after non-bang authorize before save does not stamp decided_at" do
      with_tenant(TENANT) do
        referral = referral_ready_to_authorize!
        @created_referral_ids << referral.id
        travel_to(denver_local_time(2001, 4, 11, 12, 0, 0)) do
          assert referral.authorize
          referral.status = "committee_review"
          referral.save!
        end
        referral.reload
        assert_equal "committee_review", referral.status
        assert_nil referral.decided_at
      end
    end

    test "status rewrite after non-bang mark_deferred to another decided status before save does not stamp decided_at" do
      with_tenant(TENANT) do
        referral = referral_in_priority_assignment_for_deferral!
        @created_referral_ids << referral.id
        travel_to(denver_local_time(2001, 4, 19, 10, 0, 0)) do
          assert referral.mark_deferred
          referral.status = "denied"
          referral.save!
        end
        referral.reload
        assert_equal "denied", referral.status
        assert_nil referral.decided_at
      end
    end

    test "status rewrite after non-bang mark_denied to another decided status before save does not stamp decided_at" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        travel_to(denver_local_time(2001, 4, 28, 9, 0, 0)) do
          assert referral.mark_denied
          referral.status = "authorized"
          referral.save!
        end
        referral.reload
        assert_equal "authorized", referral.status
        assert_nil referral.decided_at
      end
    end

    test "non-bang mark_denied with same status rewrite before save sets decided_at" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        freeze = denver_local_time(2001, 5, 3, 14, 0, 0)
        travel_to(freeze) do
          assert referral.mark_denied
          referral.status = "denied"
          referral.save!
        end
        referral.reload
        assert_equal "denied", referral.status
        refute_nil referral.decided_at
        assert_in_delta freeze.to_f, referral.decided_at.to_f, 2.0
      end
    end

    test "rolled-back save without decision clock event does not select decision clock timestamps" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        statements = capture_sql do
          travel_to(denver_local_time(2001, 4, 22, 10, 0, 0)) do
            PrcReferral.transaction do
              referral.update!(estimated_cost: 12_345)
              raise ActiveRecord::Rollback
            end
          end
        end
        assert_no_decision_clock_timestamp_select_on_prc_referrals!(statements)
      end
    end

    test "stale instance mark_denied! does not move decided_at set by another instance" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        a = PrcReferral.find(referral.id)
        b = PrcReferral.find(referral.id)
        t1 = denver_local_time(2001, 4, 10, 9, 0, 0)
        t2 = denver_local_time(2001, 4, 15, 9, 0, 0)
        travel_to(t1) { a.mark_denied! }
        travel_to(t2) { b.mark_denied! }
        stored = PrcReferral.unscoped.find(referral.id).decided_at
        refute_nil stored
        assert_in_delta t1.to_f, stored.to_f, 2.0
      end
    end

    test "stale instance submit! does not move submitted_at set by another instance" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        a = PrcReferral.find(referral.id)
        b = PrcReferral.find(referral.id)
        t1 = denver_local_time(2001, 4, 6, 10, 0, 0)
        t2 = denver_local_time(2001, 4, 7, 10, 0, 0)
        travel_to(t1) { a.submit! }
        travel_to(t2) { b.submit! }
        stored = PrcReferral.unscoped.find(referral.id).submitted_at
        refute_nil stored
        assert_in_delta t1.to_f, stored.to_f, 2.0
      end
    end

    test "non-bang submit begin_eligibility_review and save stamps submitted_at" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        freeze = denver_local_time(2001, 4, 5, 11, 0, 0)
        travel_to(freeze) do
          assert referral.submit
          referral.begin_eligibility_review
          referral.save!
        end
        referral.reload
        refute_nil referral.submitted_at
        assert_in_delta freeze.to_f, referral.submitted_at.to_f, 2.0
      end
    end

    test "non-bang submit then draft rewrite before save does not stamp submitted_at" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        travel_to(denver_local_time(2001, 4, 5, 11, 0, 0)) do
          assert referral.submit
          referral.status = "draft"
          referral.save!
        end
        assert_nil PrcReferral.unscoped.find(referral.id).submitted_at
      end
    end

    test "rolled-back non-bang submit before row is saved then save stamps submit time" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        travel_to(denver_local_time(2001, 4, 6, 8, 0, 0)) do
          ActiveRecord::Base.transaction do
            referral.update!(estimated_cost: 10)
            assert referral.submit
            raise ActiveRecord::Rollback
          end
        end
        refute_equal "submitted", PrcReferral.find(referral.id).status
        assert_nil PrcReferral.unscoped.find(referral.id).submitted_at
        save_at = denver_local_time(2001, 4, 7, 9, 0, 0)
        travel_to(save_at) { referral.save! }
        referral.reload
        assert_equal "submitted", referral.status
        refute_nil referral.submitted_at
        assert_in_delta save_at.to_f, referral.submitted_at.to_f, 2.0
      end
    end

    test "raising mark_denied! uniqueness failure then eligibility_review save keeps decided_at nil" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        other = draft_referral!
        @created_referral_ids << other.id
        original_identifier = referral.referral_identifier
        travel_to(denver_local_time(2001, 4, 3, 18, 0, 0)) do
          referral.referral_identifier = other.referral_identifier
          referral.define_singleton_method(:valid?) { |*| true }
          begin
            referral.mark_denied!
          rescue ActiveRecord::ActiveRecordError
          end
          if referral.singleton_methods(false).include?(:valid?)
            referral.singleton_class.send(:remove_method, :valid?)
          end
          referral.referral_identifier = original_identifier
          referral.status = "eligibility_review"
          referral.save!
        end
        assert_nil PrcReferral.unscoped.find(referral.id).decided_at
        referral.reload
        assert_equal "eligibility_review", referral.status
        assert_nil referral.decided_at
      end
    end

    test "non-bang submit failed begin_eligibility_review bang then valid save stamps submitted_at" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        original_identifier = referral.referral_identifier
        freeze = denver_local_time(2001, 4, 5, 11, 0, 0)
        travel_to(freeze) do
          assert referral.submit
          referral.referral_identifier = ""
          refute referral.begin_eligibility_review!
          referral.referral_identifier = original_identifier
          referral.save!
        end
        referral.reload
        refute_nil referral.submitted_at
        assert_in_delta freeze.to_f, referral.submitted_at.to_f, 2.0
      end
    end

    test "rolled-back submit! and begin_eligibility_review then save stamps submitted_at" do
      with_tenant(TENANT) do
        referral = draft_referral!
        @created_referral_ids << referral.id
        freeze = denver_local_time(2001, 4, 6, 10, 0, 0)
        travel_to(freeze) do
          PrcReferral.transaction do
            referral.submit!
            referral.begin_eligibility_review
            raise ActiveRecord::Rollback
          end
          referral.save!
        end
        referral.reload
        refute_nil referral.submitted_at
        assert_in_delta freeze.to_f, referral.submitted_at.to_f, 2.0
      end
    end

    test "referral created and submitted in rolled-back transaction persists draft without submitted_at" do
      with_tenant(TENANT) do
        kase = Corvid::Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
        referral = nil
        travel_to(denver_local_time(2001, 4, 6, 12, 0, 0)) do
          PrcReferral.transaction do
            referral = PrcReferral.create!(
              case: kase,
              referral_identifier: "rf_dc_rb_create_#{SecureRandom.hex(4)}",
              facility_identifier: FACILITY
            )
            referral.submit!
            raise ActiveRecord::Rollback
          end
        end
        referral.status = "draft"
        referral.save!
        @created_referral_ids << referral.id
        assert_nil PrcReferral.unscoped.find(referral.id).submitted_at
      end
    end

    test "stale instance mark_denied! leaves in-memory decided_at at first denial time" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        a = PrcReferral.find(referral.id)
        b = PrcReferral.find(referral.id)
        t1 = denver_local_time(2001, 4, 10, 9, 0, 0)
        t2 = denver_local_time(2001, 4, 15, 9, 0, 0)
        travel_to(t1) { b.mark_denied! }
        travel_to(t2) { a.mark_denied! }
        assert_in_delta t1.to_f, a.decided_at.to_f, 2.0
      end
    end

    test "mark_denied! does not issue exclusive FOR UPDATE on corvid_prc_referrals" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        statements = capture_sql do
          travel_to(denver_local_time(2001, 4, 26, 9, 0, 0)) { referral.mark_denied! }
        end
        assert_no_exclusive_for_update_on_prc_referrals!(statements)
      end
    end

    test "dup does not copy submitted_at or decided_at" do
      with_tenant(TENANT) do
        referral = referral_in_eligibility_review!
        @created_referral_ids << referral.id
        travel_to(denver_local_time(2001, 4, 6, 10, 0, 0)) do
          referral.mark_denied!
        end
        referral.reload
        refute_nil referral.submitted_at
        refute_nil referral.decided_at
        copy = referral.dup
        copy.referral_identifier = "dup_dc_#{SecureRandom.hex(4)}"
        copy.save!
        @created_referral_ids << copy.id
        assert_nil copy.submitted_at
        assert_nil copy.decided_at
      end
    end

    private

    def during_workflow_fixture_time
      return yield if @during_workflow_fixture_time

      @during_workflow_fixture_time = true
      begin
        travel_to(denver_local_time(2001, 4, 1, 10, 0, 0)) { yield }
      ensure
        @during_workflow_fixture_time = false
      end
    end

    def referral_in_eligibility_review!
      during_workflow_fixture_time { super }
    end

    def referral_ready_to_authorize!
      during_workflow_fixture_time { super }
    end

    def referral_in_priority_assignment_for_deferral!
      during_workflow_fixture_time do
        referral = referral_in_eligibility_review!
        complete_checklist_and_management!(referral, approver: "usr_dc_mgr")
        exhaust_alternate_resources!(referral)
        referral.verify_alternate_resources!
        referral.update!(medical_priority: 2, flagged_for_review: false, estimated_cost: 5_000)
        referral.reload
      end
    end

    def delete_created_fixture_rows!
      delete_created_fixture_rows(referral_ids: @created_referral_ids)
      @created_referral_ids = []
    end

    def draft_referral!
      super(prefix: "rf_dc_", track: @created_referral_ids)
    end

    def complete_checklist_and_management!(referral, approver: "usr_dc_mgr")
      super(referral, approver: approver)
    end

    def assert_no_exclusive_for_update_on_prc_referrals!(statements)
      bad = statements.select do |sql|
        next false unless sql.match?(/corvid_prc_referrals/i)

        sql.match?(/FOR\s+UPDATE\b/i) && !sql.match?(/FOR\s+NO\s+KEY\s+UPDATE/i)
      end
      assert_empty bad, "expected no exclusive FOR UPDATE on corvid_prc_referrals, got: #{bad.join('; ')}"
    end

    def assert_no_decision_clock_timestamp_select_on_prc_referrals!(statements)
      bad = statements.select do |sql|
        next false unless sql.match?(/corvid_prc_referrals/i)
        next false unless sql.match?(/SELECT/i)

        sql.match?(/submitted_at/i) && sql.match?(/decided_at/i)
      end
      assert_empty bad,
                   "expected no submitted_at/decided_at SELECT on corvid_prc_referrals, got: #{bad.join('; ')}"
    end
  end
end
