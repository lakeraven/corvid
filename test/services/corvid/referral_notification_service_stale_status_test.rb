# frozen_string_literal: true

require "test_helper"

# Issue #916: the service only trusts a status that the in-memory referral
# and the database agree on, and an idempotent re-emit never aborts an
# enclosing transaction.
module Corvid
  class ReferralNotificationServiceStaleStatusTest < ActiveSupport::TestCase
    TENANT = "tnt_pn_stale"
    FACILITY = "fac_pn_stale"

    test "a stale in-memory status could not determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        PrcReferral.find(referral.id).update_column(:status, "eligibility_review")

        result = ReferralNotificationService.new.notify_status_change(referral)

        assert_equal :could_not_determine, result.outcome
        assert_nil result.notification
        assert_equal 0, PatientNotification.unscoped.count
      end
    end

    test "an unsaved status change could not determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "priority_assignment")
        referral.status = "authorized"

        result = ReferralNotificationService.new.notify_status_change(referral)

        assert_equal :could_not_determine, result.outcome
        assert_equal 0, PatientNotification.unscoped.count
      end
    end

    test "a duplicate emit inside an enclosing transaction leaves it usable" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")

        ActiveRecord::Base.transaction do
          first = ReferralNotificationService.new.notify_status_change(referral)
          second = ReferralNotificationService.new.notify_status_change(referral)

          assert_equal :emitted, first.outcome
          assert_equal :already_emitted, second.outcome
          assert_equal 1, PatientNotification.where(prc_referral_id: referral.id).count
        end
      end
    end

    test "documentation needed on a stale referral could not determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        PrcReferral.find(referral.id).update_column(:status, "cancelled")

        result = ReferralNotificationService.new.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_stale", document_types: %w[insurance_card]
        )

        assert_equal :could_not_determine, result.outcome
        assert_equal 0, PatientNotification.unscoped.count
      end
    end

    private

    def create_referral(status:)
      kase = Case.create!(patient_identifier: "pt_pn_stale_#{SecureRandom.hex(3)}", facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "SR-PN-ST-#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: status
      )
    end
  end
end
