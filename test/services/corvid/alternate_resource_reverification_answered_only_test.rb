# frozen_string_literal: true

require "test_helper"

# Issue #136: event-time re-verification must not confirm unconfirmed automatic
# suggestions (not_checked / checking rows).
class Corvid::AlternateResourceReverificationAnsweredOnlyTest < ActiveSupport::TestCase
  TENANT = "tnt_test"
  FACILITY = "fac_test"
  PATIENT = "pt_reverify_suggest_1"

  setup do
    @verify_calls = []
    calls = @verify_calls
    Corvid.adapter.define_singleton_method(:verify_eligibility) do |patient_identifier, resource_type|
      calls << [ patient_identifier, resource_type ]
      { eligible: false }
    end
  end

  test "reverify_stale! skips not_checked suggestions and still refreshes stale answered rows" do
    with_tenant(TENANT) do
      travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
        referral = create_referral!
        dos = Date.new(2025, 6, 15)
        suggestion_at = Time.zone.parse("2025-06-20 10:00:00 UTC")

        medicaid = referral.alternate_resource_checks.find_or_create_by!(resource_type: "medicaid")
        medicaid.update_columns(
          status: "not_checked",
          checked_at: nil,
          auto_verification_result: "not_enrolled",
          auto_verified_at: suggestion_at
        )

        medicare_d = referral.alternate_resource_checks.find_or_create_by!(resource_type: "medicare_d")
        medicare_d.update!(status: "not_enrolled")
        medicare_d.update!(checked_at: 31.days.ago)

        @verify_calls.clear
        Corvid::AlternateResourceReverification.reverify_stale!(referral, date_of_service: dos)

        assert_empty @verify_calls.select { |_pid, type| type == "medicaid" },
          "expected no adapter call for not_checked medicaid suggestion"

        assert_equal [ [ PATIENT, "medicare_d" ] ], @verify_calls

        medicaid.reload
        assert_equal "not_checked", medicaid.status
        assert_nil medicaid.checked_at
        assert_equal "not_enrolled", medicaid.auto_verification_result
        assert_equal suggestion_at, medicaid.auto_verified_at
      end
    end
  end

  test "reverify_stale! skips checking rows" do
    with_tenant(TENANT) do
      travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
        referral = create_referral!
        dos = Date.new(2025, 6, 15)
        suggestion_at = Time.zone.parse("2025-06-21 11:00:00 UTC")

        medicare_a = referral.alternate_resource_checks.find_or_create_by!(resource_type: "medicare_a")
        medicare_a.update_columns(
          status: "checking",
          checked_at: nil,
          auto_verification_result: "not_enrolled",
          auto_verified_at: suggestion_at
        )

        medicare_d = referral.alternate_resource_checks.find_or_create_by!(resource_type: "medicare_d")
        medicare_d.update!(status: "not_enrolled")
        medicare_d.update!(checked_at: 31.days.ago)

        @verify_calls.clear
        Corvid::AlternateResourceReverification.reverify_stale!(referral, date_of_service: dos)

        assert_empty @verify_calls.select { |_pid, type| type == "medicare_a" }

        assert_equal [ [ PATIENT, "medicare_d" ] ], @verify_calls

        medicare_a.reload
        assert_equal "checking", medicare_a.status
        assert_nil medicare_a.checked_at
        assert_equal "not_enrolled", medicare_a.auto_verification_result
        assert_equal suggestion_at, medicare_a.auto_verified_at
      end
    end
  end

  test "verify_alternate_resources! does not advance while automatic not_enrolled suggestions stay unconfirmed" do
    with_tenant(TENANT) do
      referral = create_referral_in_alternate_resource_review!
      auto_adapter = recording_adapter(default: { eligible: false })
      Corvid::AlternateResourceAutoVerification.new(adapter: auto_adapter).run(referral)
      referral.alternate_resource_checks.reload

      non_auto_types = Corvid::AlternateResourceCheck::RESOURCE_TYPES -
        Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES
      non_auto_types.each do |type|
        referral.alternate_resource_checks.find_by!(resource_type: type).update!(status: "not_enrolled")
      end

      Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES.each do |type|
        check = referral.alternate_resource_checks.find_by!(resource_type: type)
        assert_equal "not_checked", check.status
        assert_equal "not_enrolled", check.auto_verification_result
        assert_nil check.checked_at
      end

      @verify_calls.clear
      refute referral.verify_alternate_resources!
      assert_equal "alternate_resource_review", referral.reload.status

      Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES.each do |type|
        check = referral.alternate_resource_checks.find_by!(resource_type: type)
        assert_equal "not_checked", check.status, "expected #{type} to stay not_checked"
        assert_nil check.checked_at, "expected #{type} checked_at to stay nil"
      end

      Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES.each do |type|
        referral.alternate_resource_checks.find_by!(resource_type: type).update!(status: "not_enrolled")
      end

      assert referral.verify_alternate_resources!
      assert_equal "priority_assignment", referral.reload.status
    end
  end

  test "reverify_stale! does not pre-fill enrolled on not_checked when adapter would return eligible" do
    with_tenant(TENANT) do
      travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
        referral = create_referral!
        dos = Date.new(2025, 6, 15)
        suggestion_at = Time.zone.parse("2025-06-19 09:00:00 UTC")

        private_insurance = referral.alternate_resource_checks.find_or_create_by!(resource_type: "private_insurance")
        private_insurance.update_columns(
          status: "not_checked",
          checked_at: nil,
          auto_verification_result: "not_enrolled",
          auto_verified_at: suggestion_at
        )

        eligible_adapter = eligible_recording_adapter
        Corvid::AlternateResourceReverification.reverify_stale!(
          referral, date_of_service: dos, adapter: eligible_adapter
        )

        assert_empty eligible_adapter.calls

        private_insurance.reload
        assert_equal "not_checked", private_insurance.status
        assert_nil private_insurance.checked_at
        assert_equal "not_enrolled", private_insurance.auto_verification_result
        assert_equal suggestion_at, private_insurance.auto_verified_at
      end
    end
  end

  private

  def create_referral!
    kase = Corvid::Case.create!(
      patient_identifier: PATIENT,
      lifecycle_status: "intake",
      facility_identifier: FACILITY
    )
    Corvid::PrcReferral.create!(
      case: kase,
      referral_identifier: "rf_reverify_suggest_#{SecureRandom.hex(4)}",
      facility_identifier: FACILITY
    )
  end

  def create_referral_in_alternate_resource_review!
    referral = create_referral!
    referral.update!(estimated_cost: 5_000)
    seed_adapter(referral)
    referral.submit!
    referral.begin_eligibility_review!
    complete_non_approval_checklist!(referral)
    referral.request_management_approval!
    referral.pending_approval_by = "mgr_reverify_other"
    referral.approve_management!
    assert_equal "alternate_resource_review", referral.status
    referral
  end

  def seed_adapter(referral)
    Corvid.adapter.add_referral(
      referral.referral_identifier,
      patient_identifier: PATIENT,
      status: "pending",
      estimated_cost: 5_000,
      service_requested: "TEST"
    )
  end

  def complete_non_approval_checklist!(referral)
    checklist = referral.eligibility_checklist || referral.create_eligibility_checklist!(
      tenant_identifier: referral.tenant_identifier,
      facility_identifier: referral.facility_identifier
    )
    checklist.verify_item!(:application_complete, by: "clerk_reverify_test")
    checklist.verify_item!(:identity_verified, source: "manual")
    checklist.verify_item!(:insurance_verified, source: "manual")
    checklist.verify_item!(:residency_verified, source: "manual")
    checklist.verify_item!(:enrollment_verified, source: "manual")
    checklist.verify_item!(:clinical_necessity_documented, source: "manual")
  end

  def recording_adapter(default:)
    RecordingReverifyAdapter.new(default: default)
  end

  def eligible_recording_adapter
    EligibleRecordingReverifyAdapter.new
  end

  class RecordingReverifyAdapter
    attr_reader :calls

    def initialize(default:)
      @default = default
      @calls = []
    end

    def verify_eligibility(patient_identifier, resource_type)
      @calls << [ patient_identifier, resource_type ]
      @default
    end
  end

  class EligibleRecordingReverifyAdapter
    attr_reader :calls

    def initialize
      @calls = []
    end

    def verify_eligibility(patient_identifier, resource_type)
      @calls << [ patient_identifier, resource_type ]
      {
        eligible: true,
        coverage_start: Date.new(2025, 1, 1),
        coverage_end: Date.new(2025, 12, 31)
      }
    end
  end
end
