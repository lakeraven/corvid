# frozen_string_literal: true

require "test_helper"

class Corvid::VaultTextGatewayModelsTest < ActiveSupport::TestCase
  TENANT = "tnt_vault_gw_models"
  RETURNED_TOKEN = "nt_recording_gateway_001"
  SYNTHETIC_REASON_TEXT = "SYNTHETIC_DENIAL_REASON_ALPHA"

  class RecordingVaultTextGateway
    attr_reader :calls

    def initialize(store_token: RETURNED_TOKEN, raise_on_store: nil)
      @calls = []
      @store_token = store_token
      @raise_on_store = raise_on_store
    end

    def store(case_token:, kind:, text:)
      @calls << [ :store, case_token, kind, text ]
      raise @raise_on_store if @raise_on_store

      @store_token
    end

    def fetch(_token)
      nil
    end

    def dereference(_token)
      nil
    end
  end

  class FailAfterVaultTextGateway
    attr_reader :calls

    def initialize(fail_after:, store_token: RETURNED_TOKEN)
      @calls = []
      @fail_after = fail_after
      @store_token = store_token
      @store_count = 0
    end

    def store(case_token:, kind:, text:)
      @calls << [ :store, case_token, kind, text ]
      @store_count += 1
      if @store_count > @fail_after
        raise Corvid::VaultTextGateway::StoreError.new("vault store failed after limit")
      end

      @store_token
    end

    def fetch(_token)
      nil
    end

    def dereference(_token)
      nil
    end
  end

  setup do
    @original_adapter = Corvid.adapter
    @recording = RecordingVaultTextGateway.new
    Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }
  end

  teardown do
    Corvid.reset_configuration!
    Corvid.configure { |c| c.adapter = @original_adapter }
  end

  def with_vault_text_gateway(gateway)
    previous = Corvid.configuration.vault_text_gateway
    Corvid.configure { |c| c.vault_text_gateway = gateway }
    yield
  ensure
    Corvid.configure { |c| c.vault_text_gateway = previous }
  end

  def build_case
    with_tenant(TENANT) do
      Corvid::Case.create!(patient_identifier: "pt_vault_gw_001")
    end
  end

  def build_referral(status: "draft", emergency: false, notification_date: nil)
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_ref_#{SecureRandom.hex(3)}")
      Corvid::PrcReferral.create!(
        case: kase,
        referral_identifier: "SR#{SecureRandom.hex(4)}",
        emergency_flag: emergency,
        notification_date: notification_date,
        status: status
      )
    end
  end

  def complete_non_approval_checklist!(referral)
    checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
      tenant_identifier: referral.tenant_identifier,
      facility_identifier: referral.facility_identifier
    )
    checklist.verify_item!(:application_complete, by: "clerk_vault")
    checklist.verify_item!(:identity_verified, source: "manual")
    checklist.verify_item!(:insurance_verified, source: "manual")
    checklist.verify_item!(:residency_verified, source: "manual")
    checklist.verify_item!(:enrollment_verified, source: "manual")
    checklist.verify_item!(:clinical_necessity_documented, source: "manual")
  end

  def referral_in_management_approval
    with_tenant(TENANT) do
      referral = build_referral
      referral.submit!
      referral.begin_eligibility_review!
      complete_non_approval_checklist!(referral)
      referral.request_management_approval!
      referral
    end
  end

  def assert_unchanged(expected, actual, label)
    if expected.nil?
      assert_nil actual, label
    else
      assert_equal expected, actual, label
    end
  end

  # -- source contract -------------------------------------------------------

  test "no model file calls adapter.store_text directly" do
    models_root = File.expand_path("../../../app/models", __dir__)
    offenders = Dir.glob("#{models_root}/**/*.rb").select do |path|
      File.read(path).include?("adapter.store_text")
    end

    assert_empty offenders,
                 "models must route vault writes through Corvid.vault_text_gateway, not adapter.store_text: #{offenders.inspect}"
  end

  # -- Determinable#record_determination! ------------------------------------

  test "denied determination stores reasons via vault_text_gateway" do
    kase = build_case
    with_vault_text_gateway(@recording) do
    with_tenant(TENANT) do
      kase.record_determination!(outcome: "denied", reasons: [ "First", "Second" ])

      store_calls = @recording.calls.select { |c| c.first == :store }
      assert_equal 1, store_calls.size
      _op, case_token, kind, text = store_calls.first
      assert_equal kase.id.to_s, case_token
      assert_equal :reason, kind
      assert_equal "First; Second", text

      determination = kase.determinations.last
      assert_equal RETURNED_TOKEN, determination.reasons_token
      refute_equal text, determination.reasons_token
    end
    end
  end

  test "denied determination with no reasons stores Denied via vault_text_gateway" do
    kase = build_case
    with_vault_text_gateway(@recording) do
    with_tenant(TENANT) do
      kase.record_determination!(outcome: "denied", reasons: [])

      _op, _case_token, kind, text = @recording.calls.first
      assert_equal :reason, kind
      assert_equal "Denied", text

      assert_equal RETURNED_TOKEN, kase.determinations.last.reasons_token
    end
    end
  end

  test "record_determination! propagates StoreError and creates no determination row" do
    kase = build_case
    failing = RecordingVaultTextGateway.new(
      raise_on_store: Corvid::VaultTextGateway::StoreError.new("vault store failed")
    )

    with_vault_text_gateway(failing) do
      with_tenant(TENANT) do
        assert_no_difference -> { Corvid::Determination.count } do
          assert_raises(Corvid::VaultTextGateway::StoreError) do
            kase.record_determination!(outcome: "denied", reasons: [ SYNTHETIC_REASON_TEXT ])
          end
        end
      end
    end
  end

  # -- PrcReferral vault writes ----------------------------------------------

  test "document_late_notification! routes store through vault_text_gateway" do
    ref = build_referral(emergency: true, notification_date: 100.hours.ago)
    with_vault_text_gateway(@recording) do
    with_tenant(TENANT) do
      ref.document_late_notification!(
        reason: SYNTHETIC_REASON_TEXT,
        documented_by: "pract_vault_1"
      )

      _op, case_token, kind, text = @recording.calls.last
      assert_equal ref.case.id.to_s, case_token
      assert_equal :reason, kind
      assert_equal SYNTHETIC_REASON_TEXT, text

      ref.reload
      assert_equal RETURNED_TOKEN, ref.late_notification_reason_token
      refute_equal SYNTHETIC_REASON_TEXT, ref.late_notification_reason_token
    end
    end
  end

  test "document_late_notification! leaves referral unchanged when gateway raises StoreError" do
    ref = build_referral(emergency: true, notification_date: 100.hours.ago)
    with_tenant(TENANT) do
      ref.reload
      before_token = ref.late_notification_reason_token
      before_at = ref.late_notification_documented_at
      failing = RecordingVaultTextGateway.new(
        raise_on_store: Corvid::VaultTextGateway::StoreError.new("vault store failed")
      )

      with_vault_text_gateway(failing) do
        assert_raises(Corvid::VaultTextGateway::StoreError) do
          ref.document_late_notification!(
            reason: SYNTHETIC_REASON_TEXT,
            documented_by: "pract_vault_2"
          )
        end
      end

      ref.reload
      assert_unchanged before_token, ref.late_notification_reason_token, "late_notification_reason_token"
      assert_unchanged before_at, ref.late_notification_documented_at, "late_notification_documented_at"
    end
  end

  test "approve_exception_review! routes store through vault_text_gateway" do
    ref = build_referral(emergency: true, notification_date: 100.hours.ago)
    rationale = "SYNTHETIC_RATIONALE_APPROVE"
    with_vault_text_gateway(@recording) do
    with_tenant(TENANT) do
      ref.approve_exception_review!(rationale: rationale, approved_by: "pract_vault_3")

      _op, case_token, kind, text = @recording.calls.last
      assert_equal ref.case.id.to_s, case_token
      assert_equal :rationale, kind
      assert_equal rationale, text

      ref.reload
      assert_equal RETURNED_TOKEN, ref.exception_rationale_token
    end
    end
  end

  test "approve_exception_review! leaves referral unchanged when gateway raises StoreError" do
    ref = build_referral(emergency: true, notification_date: 100.hours.ago)
    with_tenant(TENANT) do
      ref.reload
      before = ref.slice(:exception_approved, :exception_rationale_token, :exception_reviewed_at)
      failing = RecordingVaultTextGateway.new(
        raise_on_store: Corvid::VaultTextGateway::StoreError.new("vault store failed")
      )

      with_vault_text_gateway(failing) do
        assert_raises(Corvid::VaultTextGateway::StoreError) do
          ref.approve_exception_review!(rationale: "x", approved_by: "pract_vault_4")
        end
      end

      ref.reload
      assert_unchanged before["exception_approved"], ref.exception_approved, "exception_approved"
      assert_unchanged before["exception_rationale_token"], ref.exception_rationale_token, "exception_rationale_token"
      assert_unchanged before["exception_reviewed_at"], ref.exception_reviewed_at, "exception_reviewed_at"
    end
  end

  test "deny_exception_review! routes store through vault_text_gateway" do
    ref = build_referral(
      emergency: true,
      notification_date: 100.hours.ago,
      status: "exception_review"
    )
    rationale = "SYNTHETIC_RATIONALE_DENY"
    with_vault_text_gateway(@recording) do
    with_tenant(TENANT) do
      ref.deny_exception_review!(rationale: rationale, denied_by: "pract_vault_5")

      store_calls = @recording.calls.select { |c| c.first == :store }
      assert_equal [
        [ :store, ref.case.id.to_s, :rationale, rationale ],
        [ :store, ref.id.to_s, :reason, "Denied" ]
      ], store_calls
      rationale_calls = store_calls.select { |_op, _case_token, kind, _text| kind == :rationale }
      assert_equal 1, rationale_calls.size, "expected exactly one :rationale store call"
      _op, case_token, kind, text = rationale_calls.first
      assert_equal ref.case.id.to_s, case_token
      assert_equal :rationale, kind
      assert_equal rationale, text

      ref.reload
      assert_equal RETURNED_TOKEN, ref.exception_rationale_token
      determination = ref.determinations.last
      assert_equal "denied", determination.outcome
      assert_equal RETURNED_TOKEN, determination.reasons_token
    end
    end
  end

  test "deny_exception_review! leaves referral unchanged when gateway raises StoreError" do
    ref = build_referral(
      emergency: true,
      notification_date: 100.hours.ago,
      status: "exception_review"
    )
    with_tenant(TENANT) do
      ref.reload
      before = ref.slice(
        :exception_approved,
        :exception_rationale_token,
        :exception_reviewed_at,
        :exception_reviewed_by_identifier,
        :status
      )
      failing = RecordingVaultTextGateway.new(
        raise_on_store: Corvid::VaultTextGateway::StoreError.new("vault store failed")
      )

      with_vault_text_gateway(failing) do
        assert_no_difference -> { Corvid::Determination.count } do
          assert_raises(Corvid::VaultTextGateway::StoreError) do
            ref.deny_exception_review!(rationale: "x", denied_by: "pract_vault_6")
          end
        end
      end

      ref.reload
      assert_unchanged before["exception_approved"], ref.exception_approved, "exception_approved"
      assert_unchanged before["exception_rationale_token"], ref.exception_rationale_token, "exception_rationale_token"
      assert_unchanged before["exception_reviewed_at"], ref.exception_reviewed_at, "exception_reviewed_at"
      assert_unchanged before["exception_reviewed_by_identifier"], ref.exception_reviewed_by_identifier,
                       "exception_reviewed_by_identifier"
      assert_unchanged before["status"], ref.status, "status"
    end
  end

  test "deny_exception_review! rolls back the referral update when the determination fails inside the savepoint" do
    ref = build_referral(
      emergency: true,
      notification_date: 100.hours.ago,
      status: "exception_review"
    )
    with_tenant(TENANT) do
      ref.reload
      before = ref.slice(
        :exception_approved,
        :exception_rationale_token,
        :exception_reviewed_at,
        :exception_reviewed_by_identifier,
        :status
      )

      with_vault_text_gateway(@recording) do
        assert_no_difference -> { Corvid::Determination.count } do
          assert_raises(ActiveRecord::RecordInvalid) do
            ref.deny_exception_review!(
              rationale: "SYNTHETIC_RATIONALE_X",
              denied_by: nil
            )
          end
        end
      end

      db_ref = Corvid::PrcReferral.find(ref.id)
      assert_unchanged db_ref.exception_approved, ref.exception_approved,
                       "in-memory exception_approved must match database after rollback"
      assert_unchanged db_ref.exception_rationale_token, ref.exception_rationale_token,
                       "in-memory exception_rationale_token must match database after rollback"

      ref.reload
      assert_unchanged before["exception_approved"], ref.exception_approved, "exception_approved"
      assert_unchanged before["exception_rationale_token"], ref.exception_rationale_token, "exception_rationale_token"
      assert_unchanged before["exception_reviewed_at"], ref.exception_reviewed_at, "exception_reviewed_at"
      assert_unchanged before["exception_reviewed_by_identifier"], ref.exception_reviewed_by_identifier,
                       "exception_reviewed_by_identifier"
      assert_unchanged before["status"], ref.status, "status"
    end
  end

  test "deny_exception_review! leaves referral and determinations unchanged when Denied store fails after rationale store succeeded" do
    ref = build_referral(
      emergency: true,
      notification_date: 100.hours.ago,
      status: "exception_review"
    )
    rationale = "SYNTHETIC_RATIONALE_DENY_PARTIAL"
    denied_by = "pract_vault_fail_after"
    with_tenant(TENANT) do
      ref.reload
      before = ref.slice(
        :exception_approved,
        :exception_rationale_token,
        :exception_reviewed_at,
        :exception_reviewed_by_identifier,
        :status
      )
      fail_after_gateway = FailAfterVaultTextGateway.new(fail_after: 1)

      with_vault_text_gateway(fail_after_gateway) do
        assert_no_difference -> { Corvid::Determination.count } do
          assert_raises(Corvid::VaultTextGateway::StoreError) do
            ref.deny_exception_review!(rationale: rationale, denied_by: denied_by)
          end
        end
      end

      db_ref = Corvid::PrcReferral.find(ref.id)
      assert_unchanged db_ref.exception_approved, ref.exception_approved,
                       "in-memory exception_approved must match database after rollback"
      assert_unchanged db_ref.exception_reviewed_by_identifier, ref.exception_reviewed_by_identifier,
                       "in-memory exception_reviewed_by_identifier must match database after rollback"

      ref.reload
      assert_unchanged before["exception_approved"], ref.exception_approved, "exception_approved"
      assert_unchanged before["exception_rationale_token"], ref.exception_rationale_token, "exception_rationale_token"
      assert_unchanged before["exception_reviewed_at"], ref.exception_reviewed_at, "exception_reviewed_at"
      assert_unchanged before["exception_reviewed_by_identifier"], ref.exception_reviewed_by_identifier,
                       "exception_reviewed_by_identifier"
      assert_unchanged before["status"], ref.status, "status"

      retry_recording = RecordingVaultTextGateway.new
      with_vault_text_gateway(retry_recording) do
        ref.deny_exception_review!(rationale: rationale, denied_by: denied_by)
      end

      ref.reload
      assert_equal false, ref.exception_approved
      assert_equal denied_by, ref.exception_reviewed_by_identifier
      assert_equal RETURNED_TOKEN, ref.exception_rationale_token
      refute_nil ref.exception_reviewed_at

      denied = ref.determinations.where(outcome: "denied")
      assert_equal 1, denied.count
      refute_nil denied.first.reasons_token
    end
  end

  test "reject_management stores rejection reason via vault_text_gateway" do
    ref = referral_in_management_approval
    reason = "SYNTHETIC_MGMT_REJECT"
    with_vault_text_gateway(@recording) do
    with_tenant(TENANT) do
      ref.reload
      ref.rejecting_by = "mgr_vault_1"
      ref.rejection_reason = reason
      ref.reject_management!

      _op, case_token, kind, text = @recording.calls.last
      assert_equal ref.case.id.to_s, case_token
      assert_equal :reason, kind
      assert_equal reason, text

      ref.reload
      assert_equal RETURNED_TOKEN, ref.management_rejection_reason_token
      refute_equal reason, ref.management_rejection_reason_token
    end
    end
  end

  test "reject_management leaves referral token unchanged when gateway raises StoreError" do
    ref = referral_in_management_approval
    with_tenant(TENANT) do
      ref.reload
      before_status = ref.status
      before_token = ref.management_rejection_reason_token
      before_rejected_at = ref.management_rejected_at
      before_rejected_by = ref.management_rejected_by_identifier
      failing = RecordingVaultTextGateway.new(
        raise_on_store: Corvid::VaultTextGateway::StoreError.new("vault store failed")
      )

      with_vault_text_gateway(failing) do
        ref.rejecting_by = "mgr_vault_2"
        ref.rejection_reason = SYNTHETIC_REASON_TEXT
        assert_raises(Corvid::VaultTextGateway::StoreError) do
          ref.reject_management!
        end
      end

      ref.reload
      assert_unchanged before_status, ref.status, "status"
      assert_unchanged before_token, ref.management_rejection_reason_token, "management_rejection_reason_token"
      assert_unchanged before_rejected_at, ref.management_rejected_at, "management_rejected_at"
      assert_unchanged before_rejected_by, ref.management_rejected_by_identifier, "management_rejected_by_identifier"
    end
  end
end
