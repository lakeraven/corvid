# frozen_string_literal: true

require "test_helper"

# Issue #1215 (part of #916): the patient notification record. It is
# channel-agnostic and carries no clinical or patient-identifying free
# text, and the database ties denial-only and documentation-only fields to
# their kind.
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

    # == kind-bound fields: model ===========================================

    test "a referral_denied notification with explanation_token and appeal_info is valid" do
      with_tenant(TENANT) do
        notification = build_notification(create_referral(status: "denied"), kind: "referral_denied",
          explanation_token: "tok_pn_model", appeal_info: "Synthetic appeal template")
        assert notification.valid?, notification.errors.full_messages.inspect
      end
    end

    test "non-denied kinds may not carry explanation_token or appeal_info" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        %w[referral_submitted referral_approved documentation_needed].each do |kind|
          extra = kind == "documentation_needed" ? documentation_fields : {}
          notification = build_notification(referral, kind: kind,
            explanation_token: "tok_pn_model", appeal_info: "Synthetic appeal template", **extra)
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

    # == document type elements and tenant tie: model =======================

    test "a documentation_needed notification with a malformed document type is invalid" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        {
          "nil element" => [ nil ],
          "blank string" => [ "" ],
          "whitespace string" => [ "  " ],
          "unknown code" => [ "not_a_code" ],
          "free text" => [ "free text" ]
        }.each do |label, types|
          notification = build_notification(referral, kind: "documentation_needed",
            **documentation_fields, document_types: types)
          refute notification.valid?, "#{label} should be invalid"
          assert notification.errors[:document_types].any?, "#{label} should add an error on document_types"
        end
      end
    end

    test "a documentation_needed notification mixing a valid code with an unknown one is invalid" do
      with_tenant(TENANT) do
        notification = build_notification(create_referral(status: "submitted"),
          kind: "documentation_needed", **documentation_fields,
          document_types: %w[insurance_card not_a_code])
        refute notification.valid?
        assert notification.errors[:document_types].any?
      end
    end

    test "a notification whose tenant differs from its referral's tenant is invalid" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        mismatched = build_notification(referral, kind: "referral_submitted",
          tenant_identifier: "tnt_pn_other")
        refute mismatched.valid?
        assert mismatched.errors[:prc_referral].any?

        matching = build_notification(referral, kind: "referral_submitted",
          tenant_identifier: TENANT)
        assert matching.valid?, matching.errors.full_messages.inspect
      end
    end

    # == kind-bound fields: database ========================================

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
          PatientNotification.insert_all!([ row(referral, kind: "referral_submitted", explanation_token: "tok_pn_model") ])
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
            documentation_request_identifier: "docreq_pn_model", document_types: []) ])
        end
      end
    end

    test "the database refuses documentation fields on a non-documentation row" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        assert_refused do
          PatientNotification.insert_all!([ row(referral, kind: "referral_submitted",
            documentation_request_identifier: "docreq_pn_model") ])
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

    test "the database refuses a documentation_needed row with a malformed document type" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        [ [ nil ], [ "" ], [ "  " ], [ "not_a_code" ], [ "insurance_card", nil ] ].each do |types|
          assert_refused do
            PatientNotification.insert_all!([ row(referral, kind: "documentation_needed",
              documentation_request_identifier: "docreq_pn_model", document_types: types) ])
          end
        end
      end
    end

    test "the database accepts a documentation_needed row with every document type code" do
      with_tenant(TENANT) do
        referral = create_referral(status: "submitted")
        PatientNotification.insert_all!([ row(referral, kind: "documentation_needed",
          documentation_request_identifier: "docreq_pn_model",
          document_types: PatientNotification::DOCUMENT_TYPES) ])
        assert_equal 1, PatientNotification.unscoped.where(prc_referral_id: referral.id).count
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

    def create_referral(status: "submitted")
      kase = Case.create!(patient_identifier: "pt_pn_model_001", facility_identifier: FACILITY)
      PrcReferral.create!(
        case: kase,
        referral_identifier: "SR-PN-M-#{SecureRandom.hex(4)}",
        facility_identifier: FACILITY,
        status: status
      )
    end

    def denial_fields
      { explanation_token: "tok_pn_model", appeal_info: "Synthetic appeal template" }
    end

    def documentation_fields
      { documentation_request_identifier: "docreq_pn_model", document_types: %w[insurance_card] }
    end

    def build_notification(referral, kind:, idempotency_key: nil, **attrs)
      PatientNotification.new(
        prc_referral: referral,
        facility_identifier: referral.facility_identifier,
        kind: kind,
        referral_status: referral.status,
        next_steps: "Synthetic next steps template",
        idempotency_key: idempotency_key || "prc_referral:#{referral.id}:patient_notification:#{kind}:#{SecureRandom.hex(3)}",
        **attrs
      )
    end

    # Raw attributes for insert_all!, which skips model validations so the
    # database constraints are what is under test.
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
