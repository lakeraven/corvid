# frozen_string_literal: true

require "test_helper"
require_relative "../../support/fixture_row_cleanup"

# Issue #232 / PR #1030: deny_exception_review! must use requires_new: true so a caller
# that rescues inside its own transaction does not commit a partial deny (referral update
# without determination).
module Corvid
  class PrcReferralDenySavepointTest < ActiveSupport::TestCase
    include FixtureRowCleanup

    # Transactional tests nest every inner transaction in a savepoint on the test
    # connection transaction, masking whether deny uses requires_new: true.
    self.use_transactional_tests = false

    TENANT = "tnt_deny_sp"
    FACILITY = "fac_deny_sp"
    RETURNED_TOKEN = "nt_deny_sp_gateway_001"

    class RecordingVaultTextGateway
      attr_reader :calls

      def initialize(store_token: RETURNED_TOKEN, raise_on_store: nil, blank_reason_token: false)
        @calls = []
        @store_token = store_token
        @raise_on_store = raise_on_store
        @blank_reason_token = blank_reason_token
      end

      def store(case_token:, kind:, text:)
        @calls << [ :store, case_token, kind, text ]
        raise @raise_on_store if @raise_on_store

        return "" if @blank_reason_token && kind == :reason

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
      @original_vault_text_gateway = Corvid.configuration.vault_text_gateway
      @recording = RecordingVaultTextGateway.new
      @created_referral_ids = []
      @created_case_ids = []
      Corvid.configure do |c|
        c.adapter = Corvid::Adapters::MockAdapter.new
        c.vault_text_gateway = @recording
      end
    end

    teardown do
      delete_created_fixture_rows!
      Corvid.reset_configuration!
      Corvid.configure do |c|
        c.adapter = @original_adapter
        c.vault_text_gateway = @original_vault_text_gateway
      end
    end

    test "deny savepoint rolls back referral update when caller rescues in outer transaction" do
      denied_by = "pr_example_1"
      rationale = "SYNTHETIC_RATIONALE_SP"
      @recording = RecordingVaultTextGateway.new(blank_reason_token: true)
      Corvid.configure { |c| c.vault_text_gateway = @recording }

      with_tenant(TENANT) do
        ref = build_exception_review_referral!
        ref.reload
        before = ref.slice(
          :exception_approved,
          :exception_rationale_token,
          :exception_reviewed_at,
          :exception_reviewed_by_identifier,
          :status
        )

        caught = false
        outer_case_id = nil

        ActiveRecord::Base.transaction do
          begin
            ref.deny_exception_review!(rationale: rationale, denied_by: denied_by)
          rescue ActiveRecord::RecordInvalid
            caught = true
          end

          outer_case = Case.create!(
            patient_identifier: "pt_outer_deny_sp_#{SecureRandom.hex(3)}",
            facility_identifier: FACILITY
          )
          outer_case_id = outer_case.id
          @created_case_ids << outer_case.id
        end

        assert caught,
               "expected RecordInvalid from record_determination! after referral update when reason token is blank"

        db_ref = PrcReferral.unscoped.find(ref.id)
        assert_unchanged before["exception_approved"], db_ref.exception_approved, "exception_approved"
        assert_unchanged before["exception_rationale_token"], db_ref.exception_rationale_token,
                         "exception_rationale_token"
        assert_unchanged before["exception_reviewed_at"], db_ref.exception_reviewed_at, "exception_reviewed_at"
        assert_unchanged before["exception_reviewed_by_identifier"], db_ref.exception_reviewed_by_identifier,
                         "exception_reviewed_by_identifier"
        assert_unchanged before["status"], db_ref.status, "status"

        determination_count = Determination.unscoped.where(
          determinable_type: "Corvid::PrcReferral",
          determinable_id: ref.id
        ).count
        assert_equal 0, determination_count,
                     "savepoint rollback must not leave a determination on the referral"

        assert Case.unscoped.exists?(outer_case_id),
               "outer transaction must commit unrelated writes after rescuing deny failure"
      end
    end

    test "deny_exception_review! with nil or blank denied_by raises without vault writes or determination" do
      rationale = "SYNTHETIC text"

      with_tenant(TENANT) do
        [ nil, "  " ].each do |denied_by|
          ref = build_exception_review_referral!
          ref.reload
          before = ref.slice(
            :exception_approved,
            :exception_rationale_token,
            :exception_reviewed_at,
            :exception_reviewed_by_identifier,
            :status
          )
          @recording.calls.clear

          assert_raises(ActiveRecord::RecordInvalid) do
            ref.deny_exception_review!(rationale: rationale, denied_by: denied_by)
          end

          db_ref = PrcReferral.unscoped.find(ref.id)
          assert_unchanged before["exception_approved"], db_ref.exception_approved, "exception_approved"
          assert_unchanged before["exception_rationale_token"], db_ref.exception_rationale_token,
                           "exception_rationale_token"
          assert_unchanged before["exception_reviewed_at"], db_ref.exception_reviewed_at, "exception_reviewed_at"
          assert_unchanged before["exception_reviewed_by_identifier"], db_ref.exception_reviewed_by_identifier,
                           "exception_reviewed_by_identifier"
          assert_unchanged before["status"], db_ref.status, "status"

          determination_count = Determination.unscoped.where(
            determinable_type: "Corvid::PrcReferral",
            determinable_id: ref.id
          ).count
          assert_equal 0, determination_count,
                       "deny with denied_by #{denied_by.inspect} must not record a determination"
          assert_empty @recording.calls,
                       "deny with denied_by #{denied_by.inspect} must not write to the vault text gateway"
        end
      end
    end

    test "deny_exception_review! with blank rationale leaves referral unchanged and records no determination" do
      with_tenant(TENANT) do
        ref = build_exception_review_referral!
        ref.reload
        before = ref.slice(
          :exception_approved,
          :exception_rationale_token,
          :exception_reviewed_at,
          :exception_reviewed_by_identifier,
          :status
        )

        assert_raises(ActiveRecord::RecordInvalid) do
          ref.deny_exception_review!(rationale: "   ", denied_by: "pr_example_1")
        end

        db_ref = PrcReferral.unscoped.find(ref.id)
        assert_unchanged before["exception_approved"], db_ref.exception_approved, "exception_approved"
        assert_unchanged before["exception_rationale_token"], db_ref.exception_rationale_token,
                         "exception_rationale_token"
        assert_unchanged before["exception_reviewed_at"], db_ref.exception_reviewed_at, "exception_reviewed_at"
        assert_unchanged before["exception_reviewed_by_identifier"], db_ref.exception_reviewed_by_identifier,
                         "exception_reviewed_by_identifier"
        assert_unchanged before["status"], db_ref.status, "status"

        determination_count = Determination.unscoped.where(
          determinable_type: "Corvid::PrcReferral",
          determinable_id: ref.id
        ).count
        assert_equal 0, determination_count
        assert_empty @recording.calls, "blank rationale must not write to the vault text gateway"
      end
    end

    test "deny_exception_review! stores rationale text as denial reason in vault" do
      rationale = "SYNTHETIC_RATIONALE_REASON_VAULT"
      denied_by = "pr_example_1"

      with_tenant(TENANT) do
        ref = build_exception_review_referral!
        ref.deny_exception_review!(rationale: rationale, denied_by: denied_by)

        reason_stores = @recording.calls.select { |_op, _tok, kind, _text| kind == :reason }
        assert_equal 1, reason_stores.size
        assert_equal rationale, reason_stores.first[3]

        det = Determination.unscoped.find_by!(
          determinable_type: "Corvid::PrcReferral",
          determinable_id: ref.id,
          outcome: "denied"
        )
        assert_equal RETURNED_TOKEN, det.reasons_token
        refute @recording.calls.any? { |_op, _tok, _kind, text| text == "Denied" },
               'denial reason must not be the placeholder "Denied"'
      end
    end

    test "deny savepoint commits referral and determination when deny succeeds inside outer transaction" do
      denied_by = "pract_deny_sp_ctrl"
      rationale = "SYNTHETIC_RATIONALE_SP_CTRL"

      with_tenant(TENANT) do
        ref = build_exception_review_referral!
        ref.reload

        outer_case_id = nil

        ActiveRecord::Base.transaction do
          ref.deny_exception_review!(rationale: rationale, denied_by: denied_by)

          outer_case = Case.create!(
            patient_identifier: "pt_outer_deny_sp_ok_#{SecureRandom.hex(3)}",
            facility_identifier: FACILITY
          )
          outer_case_id = outer_case.id
          @created_case_ids << outer_case.id
        end

        db_ref = PrcReferral.unscoped.find(ref.id)
        assert_equal false, db_ref.exception_approved
        assert_equal RETURNED_TOKEN, db_ref.exception_rationale_token
        assert_not_nil db_ref.exception_reviewed_at
        assert_equal denied_by, db_ref.exception_reviewed_by_identifier

        denied = Determination.unscoped.where(
          determinable_type: "Corvid::PrcReferral",
          determinable_id: ref.id,
          outcome: "denied"
        )
        assert_equal 1, denied.count, "expected exactly one denied determination"
        assert_equal denied_by, denied.first.determined_by_identifier
        assert_equal RETURNED_TOKEN, denied.first.reasons_token

        assert Case.unscoped.exists?(outer_case_id),
               "outer transaction must commit unrelated writes alongside successful deny"
      end
    end

    private

    def assert_unchanged(expected, actual, label)
      if expected.nil?
        assert_nil actual, label
      else
        assert_equal expected, actual, label
      end
    end

    def delete_created_fixture_rows!
      delete_created_fixture_rows(
        referral_ids: @created_referral_ids, case_ids: @created_case_ids,
        determinations: true, patient_notifications: true
      )
      @created_referral_ids = []
      @created_case_ids = []
    end

    def build_exception_review_referral!
      kase = Case.create!(
        patient_identifier: "pt_deny_sp_#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY
      )
      @created_case_ids << kase.id unless @created_case_ids.include?(kase.id)

      referral = PrcReferral.create!(
        case: kase,
        referral_identifier: "rf_deny_sp_#{SecureRandom.hex(3)}",
        facility_identifier: FACILITY,
        emergency_flag: true,
        notification_date: 100.hours.ago,
        status: "exception_review"
      )
      @created_referral_ids << referral.id
      referral
    end
  end
end
