# frozen_string_literal: true

require "test_helper"

# Issue #916 (PR #1105 review): the status check and the notification insert
# must be one locked unit. A writer on another connection that holds the
# referral row and moves it to a terminal status before committing must not
# let a notification be emitted for the old status.
module Corvid
  class ReferralNotificationServiceLockTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    TENANT = "tnt_pn_lock"
    FACILITY = "fac_pn_lock"

    teardown do
      delete_tenant_rows!
    end

    test "documentation needed does not emit while a concurrent writer denies the referral" do
      referral = with_tenant(TENANT) { create_referral(status: "submitted") }

      result = run_against_uncommitted_status_change(referral, "denied") do
        ReferralNotificationService.new.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_lock_denied", document_types: %w[insurance_card]
        )
      end

      assert_not_emitted(result, referral)
    end

    test "documentation needed does not emit while a concurrent writer cancels the referral" do
      referral = with_tenant(TENANT) { create_referral(status: "submitted") }

      result = run_against_uncommitted_status_change(referral, "cancelled") do
        ReferralNotificationService.new.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_lock_cancelled", document_types: %w[insurance_card]
        )
      end

      assert_not_emitted(result, referral)
    end

    test "status change does not emit submitted while a concurrent writer cancels the referral" do
      referral = with_tenant(TENANT) { create_referral(status: "submitted") }

      result = run_against_uncommitted_status_change(referral, "cancelled") do
        ReferralNotificationService.new.notify_status_change(referral)
      end

      assert_not_emitted(result, referral)
      assert_equal 0, PatientNotification.unscoped
        .where(prc_referral_id: referral.id, kind: "referral_submitted").count
    end

    test "documentation needed with no concurrent writer emits once" do
      referral = with_tenant(TENANT) { create_referral(status: "submitted") }

      result = with_tenant(TENANT) do
        ReferralNotificationService.new.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_lock_control", document_types: %w[insurance_card]
        )
      end

      assert_equal :emitted, result.outcome
      assert_not_nil result.notification
      assert_equal 1, PatientNotification.unscoped.where(prc_referral_id: referral.id).count
    end

    private

    # Thread W locks the referral row, changes its status, and waits before
    # committing. Once W has signalled, thread N runs the block on its own
    # connection. N gets a bounded window while W is still open, then W
    # commits and N is joined. Returns N's Result.
    def run_against_uncommitted_status_change(referral, new_status, &service_call)
      locked = Queue.new
      release = Queue.new

      writer = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Corvid::TenantContext.with_tenant(TENANT) do
            ActiveRecord::Base.transaction do
              row = PrcReferral.unscoped
                .where(id: referral.id, tenant_identifier: TENANT)
                .lock("FOR UPDATE")
                .first!
              row.update_column(:status, new_status)
              locked << :locked
              release.pop
            end
          end
        end
      ensure
        locked << :writer_exited
      end

      assert_equal :locked, locked.pop, "writer did not lock the referral"

      notifier = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.connection.execute("SET lock_timeout = '10s'")
          begin
            Corvid::TenantContext.with_tenant(TENANT, &service_call)
          ensure
            ActiveRecord::Base.connection.execute("RESET lock_timeout")
          end
        end
      end
      notifier.report_on_exception = false
      notifier.join(1)

      release << :commit
      assert writer.join(10), "writer thread did not finish"
      writer.value
      assert notifier.join(10), "notifier thread did not finish"
      notifier.value
    ensure
      release << :commit if release && writer&.alive?
      writer&.join(10)
      notifier&.join(10)
    end

    def assert_not_emitted(result, referral)
      assert_includes %i[could_not_determine not_applicable], result.outcome,
                      "expected no emit once the referral is terminal, got #{result.outcome.inspect}"
      assert_nil result.notification
      assert_equal 0, PatientNotification.unscoped.where(prc_referral_id: referral.id).count
    end

    def create_referral(status:)
      kase = Case.create!(patient_identifier: "pt_pn_lock_#{SecureRandom.hex(3)}", facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "SR-PN-LK-#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: status
      )
    end

    def delete_tenant_rows!
      referral_ids = PrcReferral.unscoped.where(tenant_identifier: TENANT).pluck(:id)
      case_ids = Case.unscoped.where(tenant_identifier: TENANT).pluck(:id)

      PatientNotification.unscoped.where(tenant_identifier: TENANT).delete_all
      if referral_ids.any?
        Task.unscoped.where(taskable_type: PrcReferral.polymorphic_name, taskable_id: referral_ids).delete_all
        CommitteeReview.unscoped.where(prc_referral_id: referral_ids).delete_all
        AlternateResourceCheck.unscoped.where(prc_referral_id: referral_ids).delete_all
        EligibilityChecklist.unscoped.where(prc_referral_id: referral_ids).delete_all
      end
      PrcReferral.unscoped.where(tenant_identifier: TENANT).delete_all
      if case_ids.any?
        Task.unscoped.where(taskable_type: Case.polymorphic_name, taskable_id: case_ids).delete_all
      end
      Case.unscoped.where(tenant_identifier: TENANT).delete_all
    end
  end
end
