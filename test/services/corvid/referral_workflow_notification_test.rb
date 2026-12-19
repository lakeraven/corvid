# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# Issue #916 (slice 1 of #154): ReferralWorkflow#fire! emits the patient
# notification after a successful transition to submitted, authorized, or
# denied. A failed notification never undoes a committed status change, and
# a rolled-back transition leaves no notification behind.
module Corvid
  class ReferralWorkflowNotificationTest < ActiveSupport::TestCase
    # Real transactions: the rollback and commit-ordering assertions must not
    # be masked by the test's wrapping transaction.
    self.use_transactional_tests = false

    TENANT = "tnt_pn_wf"
    FACILITY = "fac_pn_wf"
    PATIENT = "pt_pn_wf_001"
    DENIER = "pract_pn_wf_001"

    class NotificationBoom < StandardError; end

    class RaisingNotificationService
      def initialize(message)
        @message = message
      end

      def notify_status_change(_referral)
        raise NotificationBoom, @message
      end

      def notify_documentation_needed(*)
        raise NotificationBoom, @message
      end
    end

    setup do
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
    end

    teardown do
      clean_corvid_tables!
    end

    test "fire!(:submit) on a draft referral emits one referral_submitted notification" do
      with_tenant(TENANT) do
        referral = create_referral(status: "draft")

        assert ReferralWorkflow.new(referral).fire!(:submit)

        notifications = PatientNotification.where(prc_referral_id: referral.id).to_a
        assert_equal 1, notifications.size
        assert_equal "referral_submitted", notifications.first.kind
        assert_equal "submitted", notifications.first.referral_status
        assert_equal TENANT, notifications.first.tenant_identifier
        assert_equal FACILITY, notifications.first.facility_identifier
      end
    end

    test "deny_exception_review! emits one referral_denied notification with the determination token" do
      with_tenant(TENANT) do
        referral = create_referral(status: "exception_review", emergency_flag: true,
          notification_date: 100.hours.ago)

        referral.deny_exception_review!(rationale: "SYNTHETIC_RATIONALE_PN_WF", denied_by: DENIER)

        assert_equal "denied", referral.reload.status
        determination = referral.determinations.where(outcome: "denied").order(:created_at).last
        assert_not_nil determination

        notifications = PatientNotification.where(prc_referral_id: referral.id).to_a
        assert_equal 1, notifications.size
        assert_equal "referral_denied", notifications.first.kind
        assert_equal determination.reasons_token, notifications.first.explanation_token
        assert notifications.first.appeal_info.present?
      end
    end

    test "a transition that does not succeed emits no new notification" do
      with_tenant(TENANT) do
        referral = create_referral(status: "draft")
        workflow = ReferralWorkflow.new(referral)
        assert workflow.fire!(:submit)
        assert_equal 1, PatientNotification.where(prc_referral_id: referral.id).count

        refute workflow.fire!(:submit), "submit from submitted must not succeed"

        assert_equal 1, PatientNotification.where(prc_referral_id: referral.id).count
      end
    end

    test "a non-trigger transition emits no notification" do
      with_tenant(TENANT) do
        referral = create_referral(status: "draft")

        assert ReferralWorkflow.new(referral).fire!(:cancel)

        assert_equal "cancelled", referral.reload.status
        assert_equal 0, PatientNotification.unscoped.count
      end
    end

    test "a failing notification service does not undo the committed status change" do
      with_tenant(TENANT) do
        referral = create_referral(status: "draft")
        secret_message = "boom for #{referral.referral_identifier}"
        log = StringIO.new
        original_logger = Rails.logger
        Rails.logger = ActiveSupport::Logger.new(log)

        fired = nil
        begin
          ReferralNotificationService.stub(:new, RaisingNotificationService.new(secret_message)) do
            fired = ReferralWorkflow.new(referral).fire!(:submit)
          end
        ensure
          Rails.logger = original_logger
        end

        assert_equal true, fired
        assert_equal "submitted", PrcReferral.unscoped.find(referral.id).status
        assert_equal 0, PatientNotification.unscoped.count

        output = log.string
        assert_includes output, NotificationBoom.name
        refute_includes output, secret_message
        refute_includes output, referral.referral_identifier
      end
    end

    test "a transition rolled back by its surrounding transaction leaves no notification" do
      with_tenant(TENANT) do
        referral = create_referral(status: "draft")

        ActiveRecord::Base.transaction do
          assert ReferralWorkflow.new(referral).fire!(:submit)
          raise ActiveRecord::Rollback
        end

        assert_equal "draft", PrcReferral.unscoped.find(referral.id).status
        assert_equal 0, PatientNotification.unscoped.count
      end
    end

    private

    def create_referral(status:, **attrs)
      kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "SR-PN-WF-#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: status,
        **attrs
      )
    end
  end
end
