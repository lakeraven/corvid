# frozen_string_literal: true

require "test_helper"

# Issue #916 (slice 1 of #154): patients are notified when a referral is
# submitted, approved, denied, or needs documents. The service emits
# channel-agnostic notification records; delivery is a later slice.
#
# Fail closed: missing or unknown data never emits a notification, and the
# outcome says whether the service could not determine (:could_not_determine)
# or determined that no notification applies (:not_applicable).
module Corvid
  class ReferralNotificationServiceTest < ActiveSupport::TestCase
    TENANT = "tnt_pn_a"
    OTHER_TENANT = "tnt_pn_b"
    FACILITY = "fac_pn_001"
    PATIENT = "pt_pn_001"
    DENIER = "pract_pn_001"
    DENIAL_REASON = "SYNTHETIC_DENIAL_REASON_PN_7Q"

    NON_TRIGGER_STATUSES = %w[
      draft eligibility_review management_approval alternate_resource_review
      priority_assignment committee_review exception_review deferred cancelled
    ].freeze

    IN_FLIGHT_STATUSES = %w[
      submitted eligibility_review management_approval alternate_resource_review
      priority_assignment committee_review exception_review
    ].freeze

    NOT_APPLICABLE_FOR_DOCUMENTS = %w[draft authorized denied deferred cancelled].freeze

    setup do
      Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
    end

    # == notify_status_change: triggers ======================================

    test "submitted referral emits one referral_submitted notification" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")

        result = service.notify_status_change(referral)

        assert_equal :emitted, result.outcome
        notification = result.notification
        assert_kind_of PatientNotification, notification
        assert notification.persisted?
        assert_equal "referral_submitted", notification.kind
        assert_equal "submitted", notification.referral_status
        assert_equal referral.id, notification.prc_referral_id
        assert notification.next_steps.present?, "next_steps must be a non-empty template"
        assert_equal 1, notification_count
      end
    end

    test "authorized referral emits one referral_approved notification with next steps" do
      with_tenant(TENANT) do
        referral = create_referral(status: "authorized")

        result = service.notify_status_change(referral)

        assert_equal :emitted, result.outcome
        notification = result.notification
        assert_equal "referral_approved", notification.kind
        assert_equal "authorized", notification.referral_status
        assert notification.next_steps.present?, "approval must carry next steps"
        assert_equal 1, notification_count
      end
    end

    test "denied referral emits one referral_denied notification carrying the denial token and appeal info" do
      with_tenant(TENANT) do
        referral = create_referral(status: "denied")
        determination = record_denial(referral)

        result = service.notify_status_change(referral)

        assert_equal :emitted, result.outcome
        notification = result.notification
        assert_equal "referral_denied", notification.kind
        assert_equal "denied", notification.referral_status
        assert_equal determination.reasons_token, notification.explanation_token
        assert notification.explanation_token.present?
        assert notification.appeal_info.present?, "denial must carry appeal info"
        assert_equal 1, notification_count
      end
    end

    test "denied notification uses the latest denied determination" do
      with_tenant(TENANT) do
        referral = create_referral(status: "denied")
        record_denial(referral, reason: "SYNTHETIC_EARLIER_REASON_PN")
        latest = travel(1.minute) { record_denial(referral, reason: "SYNTHETIC_LATER_REASON_PN") }

        result = service.notify_status_change(referral)

        assert_equal :emitted, result.outcome
        assert_equal latest.reasons_token, result.notification.explanation_token
      end
    end

    test "denied referral without a denied determination emits nothing and could not determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "denied")

        result = service.notify_status_change(referral)

        assert_equal :could_not_determine, result.outcome
        assert_nil result.notification
        assert_equal 0, notification_count
      end
    end

    test "denied referral with only a non-denied determination could not determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "denied")
        referral.record_determination!(
          outcome: "approved", decision_method: "staff_review", determined_by_identifier: DENIER
        )

        result = service.notify_status_change(referral)

        assert_equal :could_not_determine, result.outcome
        assert_nil result.notification
        assert_equal 0, notification_count
      end
    end

    test "approved and denied templates are fixed text, not referral data" do
      with_tenant(TENANT) do
        first = create_referral(status: "authorized")
        second = create_referral(status: "authorized")
        a = service.notify_status_change(first).notification
        b = service.notify_status_change(second).notification
        assert_equal a.next_steps, b.next_steps

        denied_one = create_referral(status: "denied")
        denied_two = create_referral(status: "denied")
        record_denial(denied_one)
        record_denial(denied_two)
        c = service.notify_status_change(denied_one).notification
        d = service.notify_status_change(denied_two).notification
        assert_equal c.appeal_info, d.appeal_info

        s1 = service.notify_status_change(create_referral(status: "submitted")).notification
        s2 = service.notify_status_change(create_referral(status: "submitted")).notification
        assert_equal s1.next_steps, s2.next_steps
      end
    end

    test "notification carries the referral tenant and facility" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")

        notification = service.notify_status_change(referral).notification

        assert_equal TENANT, notification.tenant_identifier
        assert_equal FACILITY, notification.facility_identifier
        assert_equal referral.facility_identifier, notification.facility_identifier
      end
    end

    # == notify_status_change: determined no =================================

    test "known non-trigger statuses emit nothing and are not applicable" do
      with_tenant(TENANT) do
        NON_TRIGGER_STATUSES.each do |status|
          referral = create_referral(status: status)

          result = service.notify_status_change(referral)

          assert_equal :not_applicable, result.outcome, "status #{status}"
          assert_nil result.notification, "status #{status}"
        end
        assert_equal 0, notification_count
      end
    end

    # == notify_status_change: could not determine ===========================

    # The status column has a NOT NULL check constraint listing known states,
    # so an unknown or blank status is written to the in-memory attribute.
    test "unknown status emits nothing and could not determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        referral[:status] = "bogus"

        result = service.notify_status_change(referral)

        assert_equal :could_not_determine, result.outcome
        assert_nil result.notification
        assert_equal 0, notification_count
      end
    end

    test "nil or blank status emits nothing and could not determine" do
      with_tenant(TENANT) do
        [ nil, "", "  " ].each do |blank|
          referral = create_referral(status: "submitted")
          referral[:status] = blank

          result = service.notify_status_change(referral)

          assert_equal :could_not_determine, result.outcome, "status #{blank.inspect}"
          assert_nil result.notification
        end
        assert_equal 0, notification_count
      end
    end

    test "nil referral could not determine" do
      with_tenant(TENANT) do
        result = service.notify_status_change(nil)

        assert_equal :could_not_determine, result.outcome
        assert_nil result.notification
        assert_equal 0, notification_count
      end
    end

    test "unsaved referral could not determine" do
      with_tenant(TENANT) do
        kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
        referral = PrcReferral.new(
          case: kase,
          referral_identifier: "SR-PN-NEW-#{SecureRandom.hex(3)}",
          facility_identifier: FACILITY,
          status: "submitted"
        )

        result = service.notify_status_change(referral)

        assert_equal :could_not_determine, result.outcome
        assert_nil result.notification
        assert_equal 0, notification_count
      end
    end

    # == idempotency =========================================================

    test "second call for the same referral and status emits nothing new and returns the same notification" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")

        first = service.notify_status_change(referral)
        second = service.notify_status_change(referral)

        assert_equal :emitted, first.outcome
        assert_equal :already_emitted, second.outcome
        assert_equal first.notification.id, second.notification.id
        assert_equal 1, notification_count
      end
    end

    test "idempotency key names the referral and kind" do
      with_tenant(TENANT) do
        referral = create_referral(status: "authorized")

        notification = service.notify_status_change(referral).notification

        assert_equal "prc_referral:#{referral.id}:patient_notification:referral_approved",
          notification.idempotency_key
      end
    end

    test "denied re-notification is idempotent" do
      with_tenant(TENANT) do
        referral = create_referral(status: "denied")
        record_denial(referral)

        first = service.notify_status_change(referral)
        second = service.notify_status_change(referral)

        assert_equal :emitted, first.outcome
        assert_equal :already_emitted, second.outcome
        assert_equal first.notification.id, second.notification.id
        assert_equal 1, notification_count
      end
    end

    test "a separate service instance still honours the idempotency key" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")

        ReferralNotificationService.new.notify_status_change(referral)
        result = ReferralNotificationService.new.notify_status_change(PrcReferral.find(referral.id))

        assert_equal :already_emitted, result.outcome
        assert_equal 1, notification_count
      end
    end

    # == tenant ==============================================================

    test "current tenant different from the referral tenant could not determine" do
      referral = with_tenant(TENANT) { create_referral(status: "submitted") }

      result = with_tenant(OTHER_TENANT) { service.notify_status_change(referral) }

      assert_equal :could_not_determine, result.outcome
      assert_nil result.notification
      assert_equal 0, notification_count
    end

    test "no tenant context could not determine" do
      referral = with_tenant(TENANT) { create_referral(status: "submitted") }
      Corvid::TenantContext.reset!

      result = service.notify_status_change(referral)

      assert_equal :could_not_determine, result.outcome
      assert_nil result.notification
      assert_equal 0, notification_count
    end

    test "a denied determination in another tenant is never used" do
      with_tenant(TENANT) do
        other = create_referral(status: "denied")
        record_denial(other)
      end

      referral_b = with_tenant(OTHER_TENANT) { create_referral(status: "denied") }

      result = with_tenant(OTHER_TENANT) { service.notify_status_change(referral_b) }

      assert_equal :could_not_determine, result.outcome
      assert_nil result.notification
      assert_equal 0, notification_count
    end

    test "a denied determination recorded in another tenant against the same referral id is never used" do
      referral_b = with_tenant(OTHER_TENANT) { create_referral(status: "denied") }

      with_tenant(TENANT) do
        forged = Determination.new(
          tenant_identifier: TENANT,
          facility_identifier: FACILITY,
          determinable_type: "Corvid::PrcReferral",
          determinable_id: referral_b.id,
          outcome: "denied",
          decision_method: "staff_review",
          determined_by_identifier: DENIER,
          reasons_token: "nt_pn_cross_tenant_forged"
        )
        forged.save!(validate: false)
      end

      result = with_tenant(OTHER_TENANT) { service.notify_status_change(referral_b) }

      assert_equal :could_not_determine, result.outcome
      assert_nil result.notification
      assert_equal 0, notification_count
    end

    # == notify_documentation_needed =========================================

    test "documentation needed on an in-flight referral emits one record with request and codes" do
      with_tenant(TENANT) do
        IN_FLIGHT_STATUSES.each do |status|
          referral = create_referral(status: status)
          request = "docreq_pn_#{status}"

          result = service.notify_documentation_needed(
            referral, request_identifier: request, document_types: %w[proof_of_residency insurance_card]
          )

          assert_equal :emitted, result.outcome, "status #{status}"
          notification = result.notification
          assert_equal "documentation_needed", notification.kind
          assert_equal status, notification.referral_status
          assert_equal request, notification.documentation_request_identifier
          assert_equal %w[proof_of_residency insurance_card], notification.reload.document_types
          assert notification.next_steps.present?
          assert_equal TENANT, notification.tenant_identifier
          assert_equal FACILITY, notification.facility_identifier
          assert_equal "prc_referral:#{referral.id}:patient_notification:documentation_needed:#{request}",
            notification.idempotency_key
        end
        assert_equal IN_FLIGHT_STATUSES.size, notification_count
      end
    end

    test "documentation needed next steps is a fixed template" do
      with_tenant(TENANT) do
        a = service.notify_documentation_needed(
          create_referral(status: "submitted"), request_identifier: "docreq_pn_a", document_types: %w[income_verification]
        ).notification
        b = service.notify_documentation_needed(
          create_referral(status: "committee_review"), request_identifier: "docreq_pn_b",
          document_types: %w[proof_of_tribal_affiliation alternate_resource_determination]
        ).notification
        assert_equal a.next_steps, b.next_steps
      end
    end

    test "every DOCUMENT_TYPES code is accepted" do
      with_tenant(TENANT) do
        referral = create_referral(status: "eligibility_review")

        result = service.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_all", document_types: PatientNotification::DOCUMENT_TYPES.dup
        )

        assert_equal :emitted, result.outcome
        assert_equal PatientNotification::DOCUMENT_TYPES, result.notification.reload.document_types
      end
    end

    test "blank request identifier could not determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        [ nil, "", "   " ].each do |blank|
          result = service.notify_documentation_needed(
            referral, request_identifier: blank, document_types: %w[insurance_card]
          )
          assert_equal :could_not_determine, result.outcome, "request #{blank.inspect}"
          assert_nil result.notification
        end
        assert_equal 0, notification_count
      end
    end

    test "empty, missing, non-array, or unknown document types could not determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        [
          [],
          nil,
          "insurance_card",
          %w[insurance_card bogus_document],
          %w[diagnosis_letter],
          [ nil ],
          [ "" ]
        ].each_with_index do |types, index|
          result = service.notify_documentation_needed(
            referral, request_identifier: "docreq_pn_bad_#{index}", document_types: types
          )
          assert_equal :could_not_determine, result.outcome, "document_types #{types.inspect}"
          assert_nil result.notification
        end
        assert_equal 0, notification_count
      end
    end

    test "draft or terminal referral is not applicable for documentation needed" do
      with_tenant(TENANT) do
        NOT_APPLICABLE_FOR_DOCUMENTS.each do |status|
          referral = create_referral(status: status)

          result = service.notify_documentation_needed(
            referral, request_identifier: "docreq_pn_#{status}", document_types: %w[insurance_card]
          )

          assert_equal :not_applicable, result.outcome, "status #{status}"
          assert_nil result.notification
        end
        assert_equal 0, notification_count
      end
    end

    test "documentation needed with nil or unsaved referral could not determine" do
      with_tenant(TENANT) do
        nil_result = service.notify_documentation_needed(
          nil, request_identifier: "docreq_pn_nil", document_types: %w[insurance_card]
        )
        assert_equal :could_not_determine, nil_result.outcome

        kase = Case.create!(patient_identifier: PATIENT, facility_identifier: FACILITY)
        unsaved = PrcReferral.new(case: kase, referral_identifier: "SR-PN-UNSAVED", facility_identifier: FACILITY,
          status: "submitted")
        unsaved_result = service.notify_documentation_needed(
          unsaved, request_identifier: "docreq_pn_unsaved", document_types: %w[insurance_card]
        )
        assert_equal :could_not_determine, unsaved_result.outcome
        assert_nil unsaved_result.notification
        assert_equal 0, notification_count
      end
    end

    test "documentation needed with unknown status could not determine" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        referral[:status] = "bogus"

        result = service.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_bogus", document_types: %w[insurance_card]
        )

        assert_equal :could_not_determine, result.outcome
        assert_equal 0, notification_count
      end
    end

    test "same documentation request twice emits one record" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")

        first = service.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_dup", document_types: %w[insurance_card]
        )
        second = service.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_dup", document_types: %w[insurance_card]
        )

        assert_equal :emitted, first.outcome
        assert_equal :already_emitted, second.outcome
        assert_equal first.notification.id, second.notification.id
        assert_equal 1, notification_count
      end
    end

    test "a different documentation request emits a second record" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")

        first = service.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_one", document_types: %w[insurance_card]
        )
        second = service.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_two", document_types: %w[income_verification]
        )

        assert_equal :emitted, first.outcome
        assert_equal :emitted, second.outcome
        refute_equal first.notification.id, second.notification.id
        assert_equal 2, notification_count
      end
    end

    test "documentation needed in a tenant other than the referral's could not determine" do
      referral = with_tenant(TENANT) { create_referral(status: "submitted") }

      result = with_tenant(OTHER_TENANT) do
        service.notify_documentation_needed(
          referral, request_identifier: "docreq_pn_xt", document_types: %w[insurance_card]
        )
      end

      assert_equal :could_not_determine, result.outcome
      assert_nil result.notification
      assert_equal 0, notification_count
    end

    # == privacy =============================================================

    test "no notification kind carries the referral identifier, patient identifier, or plain denial reason" do
      with_tenant(TENANT) do
        submitted = create_referral(status: "submitted")
        authorized = create_referral(status: "authorized")
        denied = create_referral(status: "denied")
        denial = record_denial(denied, reason: DENIAL_REASON)
        in_flight = create_referral(status: "eligibility_review")

        assert_equal DENIAL_REASON, Corvid.adapter.fetch_text(denial.reasons_token),
          "fixture: the plain reason must be stored in the vault"

        notifications = {
          "referral_submitted" => service.notify_status_change(submitted).notification,
          "referral_approved" => service.notify_status_change(authorized).notification,
          "referral_denied" => service.notify_status_change(denied).notification,
          "documentation_needed" => service.notify_documentation_needed(
            in_flight, request_identifier: "docreq_pn_priv", document_types: %w[proof_of_residency]
          ).notification
        }

        notifications.each do |kind, notification|
          assert_not_nil notification, "expected a #{kind} notification"
          assert_equal kind, notification.kind
          referral = notification.prc_referral
          forbidden = [ referral.referral_identifier, referral.case.patient_identifier, DENIAL_REASON ]

          string_values(notification.reload).each do |value|
            forbidden.each do |secret|
              refute_includes value, secret, "#{kind} notification leaks #{secret.inspect}"
            end
          end
        end

        assert_equal denial.reasons_token, notifications["referral_denied"].explanation_token
      end
    end

    private

    def service
      ReferralNotificationService.new
    end

    def notification_count
      PatientNotification.unscoped.count
    end

    def create_referral(status:)
      kase = Case.create!(patient_identifier: "#{PATIENT}_#{SecureRandom.hex(3)}", facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "SR-PN-#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: status
      )
    end

    def record_denial(referral, reason: DENIAL_REASON)
      referral.record_determination!(
        outcome: "denied",
        decision_method: "staff_review",
        determined_by_identifier: DENIER,
        reasons: [ reason ]
      )
    end

    def string_values(record)
      record.attributes.values.flat_map { |value| value.is_a?(Array) ? value : [ value ] }
        .map { |value| value.is_a?(Hash) ? value.to_json : value }
        .select { |value| value.is_a?(String) }
    end
  end
end
