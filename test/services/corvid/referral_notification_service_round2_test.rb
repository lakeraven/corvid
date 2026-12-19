# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# Issue #916 round 2 review fixes:
# 1. A denial with no denied determination (committee review) emits nothing
#    and the workflow logs that it could not determine, with no identifiers.
# 2. A documentation request_identifier with surrounding whitespace is
#    refused rather than silently normalised into a different key.
# 3. Denial-only and documentation-only fields are tied to their kind in
#    the model and the database.
module Corvid
  class ReferralNotificationServiceRound2Test < ActiveSupport::TestCase
    TENANT = "tnt_pn_r2"
    FACILITY = "fac_pn_r2"
    PATIENT = "pt_pn_r2_001"
    REVIEWER = "rv_pn_r2"
    NOT_EMITTED_LINE = "ReferralWorkflow: patient notification not emitted " \
      "outcome=could_not_determine status=denied"

    setup do
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
    end

    # == 1. denial without a determination ===================================

    test "committee review denial with no denied determination emits nothing and logs could_not_determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "committee_review")
        review = CommitteeReview.create!(
          prc_referral: referral,
          committee_date: Date.current,
          decision: "denied",
          rationale_token: "rt_pn_r2_denied",
          appeal_instructions_token: "ai_pn_r2_denied",
          facility_identifier: FACILITY,
          reviewer_identifier: REVIEWER
        )

        output = capture_log { review.apply_to_referral! }

        assert_equal "denied", referral.reload.status
        assert_equal 0, PatientNotification.unscoped.where(prc_referral_id: referral.id).count
        assert_includes output, NOT_EMITTED_LINE
        refute_includes output, referral.referral_identifier
        refute_includes output, PATIENT
        refute_includes output, "rt_pn_r2_denied"
      end
    end

    test "fire!(:mark_denied) with no determination emits nothing and logs only outcome and status" do
      with_tenant(TENANT) do
        referral = create_referral(status: "committee_review")

        fired = nil
        output = capture_log { fired = ReferralWorkflow.new(referral).fire!(:mark_denied) }

        assert fired
        assert_equal "denied", referral.reload.status
        assert_equal 0, PatientNotification.unscoped.count
        assert_includes output, NOT_EMITTED_LINE
        refute_includes output, referral.referral_identifier
        assert_equal [ NOT_EMITTED_LINE ], output.lines.map(&:chomp).grep(/not emitted/)
        refute_match(/id=|referral_identifier|pt_/, output)
      end
    end

    test "a successful emission logs no not-emitted line" do
      with_tenant(TENANT) do
        referral = create_referral(status: "draft")

        output = capture_log { assert ReferralWorkflow.new(referral).fire!(:submit) }

        assert_equal 1, PatientNotification.unscoped.where(prc_referral_id: referral.id).count
        refute_includes output, "not emitted"
      end
    end

    # == 2. request_identifier whitespace ====================================

    test "a request_identifier with surrounding whitespace could not be determined and emits nothing" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")

        [ " docreq_pn_r2", "docreq_pn_r2 ", "\tdocreq_pn_r2\n" ].each do |identifier|
          result = ReferralNotificationService.new.notify_documentation_needed(
            referral, request_identifier: identifier, document_types: %w[insurance_card]
          )

          assert_equal :could_not_determine, result.outcome, identifier.inspect
          assert_nil result.notification
        end
        assert_equal 0, PatientNotification.unscoped.count

        trimmed = ReferralNotificationService.new.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_r2", document_types: %w[insurance_card]
        )
        assert_equal :emitted, trimmed.outcome
      end
    end

    # == 3. kind-bound fields: model =========================================

    test "a referral_denied notification with explanation_token and appeal_info is valid" do
      with_tenant(TENANT) do
        notification = build_notification(create_referral(status: "denied"), kind: "referral_denied",
          explanation_token: "tok_pn_r2", appeal_info: "Synthetic appeal template")
        assert notification.valid?, notification.errors.full_messages.inspect
      end
    end

    test "non-denied kinds may not carry explanation_token or appeal_info" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        %w[referral_submitted referral_approved documentation_needed].each do |kind|
          extra = kind == "documentation_needed" ? documentation_fields : {}
          notification = build_notification(referral, kind: kind,
            explanation_token: "tok_pn_r2", appeal_info: "Synthetic appeal template", **extra)
          refute notification.valid?, kind
          assert notification.errors[:explanation_token].any?, kind
          assert notification.errors[:appeal_info].any?, kind
        end
      end
    end

    test "a documentation_needed notification with request and document types is valid" do
      with_tenant(TENANT) do
        notification = build_notification(create_referral(status: "submitted"),
          kind: "documentation_needed", **documentation_fields)
        assert notification.valid?, notification.errors.full_messages.inspect
      end
    end

    test "non-documentation kinds may not carry a documentation request or document types" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        %w[referral_submitted referral_approved referral_denied].each do |kind|
          extra = kind == "referral_denied" ? denial_fields : {}
          notification = build_notification(referral, kind: kind, **documentation_fields, **extra)
          refute notification.valid?, kind
          assert notification.errors[:documentation_request_identifier].any?, kind
          assert notification.errors[:document_types].any?, kind
        end
      end
    end

    # == 3. kind-bound fields: database ======================================

    test "the database refuses a referral_denied row without an explanation token" do
      with_tenant(TENANT) do
        referral = create_referral(status: "denied")
        assert_refused do
          PatientNotification.insert_all!([ row(referral, kind: "referral_denied", appeal_info: "Synthetic appeal") ])
        end
        assert_equal 0, PatientNotification.unscoped.count
      end
    end

    test "the database refuses clearing the token on a stored referral_denied row" do
      with_tenant(TENANT) do
        referral = create_referral(status: "denied")
        notification = build_notification(referral, kind: "referral_denied", **denial_fields)
        notification.save!

        assert_refused { notification.update_column(:explanation_token, nil) }
        assert_refused { notification.update_column(:explanation_token, "  ") }
        assert_refused { notification.update_column(:appeal_info, nil) }
      end
    end

    test "the database refuses a denial token on a non-denied row" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        assert_refused do
          PatientNotification.insert_all!([ row(referral, kind: "referral_submitted", explanation_token: "tok_pn_r2") ])
        end
      end
    end

    test "the database refuses a documentation_needed row without request or document types" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        assert_refused do
          PatientNotification.insert_all!([ row(referral, kind: "documentation_needed",
            document_types: %w[insurance_card]) ])
        end
        assert_refused do
          PatientNotification.insert_all!([ row(referral, kind: "documentation_needed",
            documentation_request_identifier: "docreq_pn_r2", document_types: []) ])
        end
      end
    end

    test "the database refuses documentation fields on a non-documentation row" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        assert_refused do
          PatientNotification.insert_all!([ row(referral, kind: "referral_submitted",
            documentation_request_identifier: "docreq_pn_r2") ])
        end
        assert_refused do
          PatientNotification.insert_all!([ row(referral, kind: "referral_approved",
            document_types: %w[insurance_card]) ])
        end
      end
    end

    test "the database accepts well-formed rows of every kind" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        [
          row(referral, kind: "referral_submitted"),
          row(referral, kind: "referral_approved"),
          row(referral, kind: "referral_denied", **denial_fields),
          row(referral, kind: "documentation_needed", **documentation_fields)
        ].each { |attributes| PatientNotification.insert_all!([ attributes ]) }
        assert_equal 4, PatientNotification.unscoped.where(prc_referral_id: referral.id).count
      end
    end

    private

    # Each refused write runs in its own savepoint so the check violation
    # does not abort the test's wrapping transaction.
    def assert_refused(&block)
      assert_raises(ActiveRecord::CheckViolation) do
        PatientNotification.transaction(requires_new: true, &block)
      end
    end

    def capture_log
      log = StringIO.new
      original_logger = Rails.logger
      Rails.logger = ActiveSupport::Logger.new(log)
      begin
        yield
      ensure
        Rails.logger = original_logger
      end
      log.string
    end

    def create_referral(status:)
      kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "SR-PN-R2-#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: status
      )
    end

    def denial_fields
      { explanation_token: "tok_pn_r2", appeal_info: "Synthetic appeal template" }
    end

    def documentation_fields
      { documentation_request_identifier: "docreq_pn_r2", document_types: %w[insurance_card] }
    end

    def build_notification(referral, kind:, **attrs)
      PatientNotification.new(
        prc_referral: referral,
        facility_identifier: referral.facility_identifier,
        kind: kind,
        referral_status: referral.status,
        next_steps: "Synthetic next steps template",
        idempotency_key: "prc_referral:#{referral.id}:patient_notification:#{kind}:#{SecureRandom.hex(3)}",
        **attrs
      )
    end

    def row(referral, kind:, **attrs)
      now = Time.current
      {
        tenant_identifier: referral.tenant_identifier,
        facility_identifier: referral.facility_identifier,
        prc_referral_id: referral.id,
        kind: kind,
        referral_status: referral.status,
        next_steps: "Synthetic next steps template",
        idempotency_key: "prc_referral:#{referral.id}:patient_notification:#{kind}:#{SecureRandom.hex(3)}",
        created_at: now,
        updated_at: now
      }.merge(attrs)
    end
  end
end
