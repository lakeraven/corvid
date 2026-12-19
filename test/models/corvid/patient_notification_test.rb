# frozen_string_literal: true

require "test_helper"

# Issue #916 (slice 1 of #154): patient notification records emitted on
# referral status changes. The record is channel-agnostic and carries no
# clinical or patient-identifying free text.
module Corvid
  class PatientNotificationTest < ActiveSupport::TestCase
    TENANT = "tnt_pn_model"
    FACILITY = "fac_pn_model"

    FORBIDDEN_COLUMN_FRAGMENTS = %w[
      diagnosis clinical patient_name patient_identifier reason_text notes
    ].freeze

    test "uses the corvid_patient_notifications table" do
      assert_equal "corvid_patient_notifications", PatientNotification.table_name
    end

    test "KINDS lists exactly the four trigger kinds" do
      assert_equal %w[referral_submitted referral_approved referral_denied documentation_needed],
        PatientNotification::KINDS
    end

    test "DOCUMENT_TYPES lists the allowed documentation codes" do
      assert_equal %w[proof_of_residency proof_of_tribal_affiliation
        alternate_resource_determination insurance_card income_verification],
        PatientNotification::DOCUMENT_TYPES
    end

    test "table carries the columns the design relies on" do
      columns = PatientNotification.column_names
      %w[
        tenant_identifier facility_identifier prc_referral_id kind referral_status
        next_steps explanation_token appeal_info documentation_request_identifier
        document_types idempotency_key created_at updated_at
      ].each do |name|
        assert_includes columns, name
      end
    end

    test "table has no column for diagnosis, clinical text, patient name or identifier, or free text" do
      PatientNotification.column_names.each do |column|
        FORBIDDEN_COLUMN_FRAGMENTS.each do |fragment|
          refute_includes column, fragment,
            "column #{column} must not hold #{fragment} data"
        end
      end
    end

    test "is tenant scoped and requires a tenant context to query" do
      assert_includes PatientNotification.ancestors, Corvid::TenantScoped
      assert_raises(Corvid::MissingTenantContextError) { PatientNotification.count }
    end

    test "belongs to a prc_referral" do
      reflection = PatientNotification.reflect_on_association(:prc_referral)
      assert_not_nil reflection
      assert_equal :belongs_to, reflection.macro
      assert_equal "Corvid::PrcReferral", reflection.class_name
    end

    test "valid with a known kind" do
      with_tenant(TENANT) do
        referral = create_referral
        PatientNotification::KINDS.each do |kind|
          notification = build_notification(referral, kind: kind)
          assert notification.valid?, "expected #{kind} to be valid: #{notification.errors.full_messages}"
        end
      end
    end

    test "invalid with an unknown kind" do
      with_tenant(TENANT) do
        notification = build_notification(create_referral, kind: "referral_bogus")
        refute notification.valid?
        assert notification.errors[:kind].any?
      end
    end

    test "invalid with a blank kind" do
      with_tenant(TENANT) do
        notification = build_notification(create_referral, kind: nil)
        refute notification.valid?
        assert notification.errors[:kind].any?
      end
    end

    test "invalid without a referral" do
      with_tenant(TENANT) do
        notification = PatientNotification.new(
          kind: "referral_submitted",
          referral_status: "submitted",
          next_steps: "Template",
          idempotency_key: "prc_referral:0:patient_notification:referral_submitted"
        )
        refute notification.valid?
      end
    end

    test "tenant_identifier defaults from the current tenant context" do
      with_tenant(TENANT) do
        notification = build_notification(create_referral, kind: "referral_submitted")
        notification.valid?
        assert_equal TENANT, notification.tenant_identifier
      end
    end

    test "idempotency_key is unique at the database level" do
      with_tenant(TENANT) do
        referral = create_referral
        key = "prc_referral:#{referral.id}:patient_notification:referral_submitted"
        build_notification(referral, kind: "referral_submitted", idempotency_key: key).save!

        duplicate = build_notification(referral, kind: "referral_submitted", idempotency_key: key)
        assert_raises(ActiveRecord::RecordNotUnique) { duplicate.save!(validate: false) }
      end
    end

    private

    def create_referral
      kase = Case.create!(patient_identifier: "pt_pn_model_001", facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "SR-PN-M-#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: "submitted"
      )
    end

    def build_notification(referral, kind:, idempotency_key: nil)
      PatientNotification.new(
        prc_referral: referral,
        facility_identifier: referral.facility_identifier,
        kind: kind,
        referral_status: referral.status,
        next_steps: "Synthetic next steps template",
        idempotency_key: idempotency_key || "prc_referral:#{referral.id}:patient_notification:#{kind}:#{SecureRandom.hex(3)}"
      )
    end
  end
end
