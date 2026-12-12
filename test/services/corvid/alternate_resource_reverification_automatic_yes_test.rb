# frozen_string_literal: true

require "test_helper"

# Issue #136: adapter "no" at event time must not overturn an automatic "yes"
# (status enrolled with auto_verification_result enrolled) until a technician
# confirms. Only adapter "yes" may refresh that row.
class Corvid::AlternateResourceReverificationAutomaticYesTest < ActiveSupport::TestCase
  TENANT = "tnt_reverify_auto_yes"
  FACILITY = "fac_reverify_auto_yes"
  PATIENT = "pt_reverify_auto_yes_1"

  COVERAGE_START = Date.new(2025, 1, 1)
  COVERAGE_END = Date.new(2025, 12, 31)

  test "reverify_stale! leaves stale automatic enrolled medicaid unchanged when adapter answers no" do
    with_tenant(TENANT) do
      travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
        referral = create_referral!
        dos = Date.new(2025, 6, 15)
        stale_checked_at = 31.days.ago.change(usec: 0)

        run_automatic_medicaid_yes!(referral)
        medicaid = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
        assert_equal "enrolled", medicaid.status
        assert_equal "enrolled", medicaid.auto_verification_result

        medicaid.update_columns(checked_at: stale_checked_at)
        stored_coverage_start = medicaid.coverage_start
        stored_coverage_end = medicaid.coverage_end
        stored_auto_verified_at = medicaid.auto_verified_at

        no_adapter = recording_adapter(default: { eligible: false })
        result = Corvid::AlternateResourceReverification.reverify_stale!(
          referral, date_of_service: dos, adapter: no_adapter
        )

        refute result
        medicaid.reload
        assert_equal "enrolled", medicaid.status
        assert_equal stale_checked_at, medicaid.checked_at
        assert_equal stored_coverage_start, medicaid.coverage_start
        assert_equal stored_coverage_end, medicaid.coverage_end
        assert_equal "enrolled", medicaid.auto_verification_result
        assert_equal stored_auto_verified_at, medicaid.auto_verified_at
      end
    end
  end

  test "reverify_stale! refreshes stale automatic enrolled medicaid when adapter answers yes" do
    with_tenant(TENANT) do
      travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
        referral = create_referral!
        dos = Date.new(2025, 6, 15)
        expected_checked_at = Time.current.change(usec: 0)
        stale_checked_at = 31.days.ago.change(usec: 0)

        run_automatic_medicaid_yes!(referral)
        medicaid = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
        medicaid.update_columns(checked_at: stale_checked_at)

        confirm_remaining_not_enrolled!(referral, except: "medicaid")

        yes_adapter = recording_adapter(
          responses: {
            "medicaid" => {
              eligible: true,
              coverage_start: COVERAGE_START,
              coverage_end: COVERAGE_END
            }
          },
          default: { eligible: false }
        )
        result = Corvid::AlternateResourceReverification.reverify_stale!(
          referral, date_of_service: dos, adapter: yes_adapter
        )

        assert result
        medicaid.reload
        assert_equal "enrolled", medicaid.status
        assert_equal expected_checked_at, medicaid.checked_at.change(usec: 0)
        assert_equal COVERAGE_START, medicaid.coverage_start
        assert_equal COVERAGE_END, medicaid.coverage_end
      end
    end
  end

  test "reverify_stale! still applies adapter no to stale technician-confirmed enrolled row" do
    with_tenant(TENANT) do
      travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
        referral = create_referral!
        dos = Date.new(2025, 6, 15)

        medicare_a = referral.alternate_resource_checks.find_or_create_by!(resource_type: "medicare_a")
        medicare_a.update!(status: "enrolled", policy_token: "STAFF-POL-ARC")
        assert_nil medicare_a.auto_verification_result
        medicare_a.update_columns(checked_at: 91.days.ago)

        no_adapter = recording_adapter(default: { eligible: false })
        Corvid::AlternateResourceReverification.reverify_stale!(
          referral, date_of_service: dos, adapter: no_adapter
        )

        medicare_a.reload
        assert_equal "not_enrolled", medicare_a.status
        assert_nil medicare_a.auto_verification_result
        assert_equal Time.current.change(usec: 0), medicare_a.checked_at.change(usec: 0)
      end
    end
  end

  test "verify_alternate_resources! refuses when stale automatic enrolled medicaid would flip on adapter no" do
    with_tenant(TENANT) do
      referral_id = nil
      travel_to Time.zone.parse("2025-07-01 12:00:00 UTC") do
        referral = create_referral_in_alternate_resource_review!
        referral_id = referral.id
        yes_adapter = medicaid_yes_recording_adapter
        Corvid::AlternateResourceAutoVerification.new(adapter: yes_adapter).run(referral)
        confirm_remaining_not_enrolled!(referral, except: "medicaid")

        medicaid = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
        assert_equal "enrolled", medicaid.status
        assert_equal "enrolled", medicaid.auto_verification_result
      end

      travel_to Time.zone.parse("2025-08-05 12:00:00 UTC") do
        referral = Corvid::PrcReferral.find(referral_id)
        Corvid.adapter.define_singleton_method(:verify_eligibility) do |_patient_identifier, _resource_type|
          { eligible: false }
        end

        refute referral.verify_alternate_resources!
        assert_equal "alternate_resource_review", referral.reload.status

        medicaid = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
        assert_equal "enrolled", medicaid.status
        assert_equal "enrolled", medicaid.auto_verification_result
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
      referral_identifier: "rf_reverify_auto_yes_#{SecureRandom.hex(4)}",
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
    referral.pending_approval_by = "mgr_reverify_auto_yes"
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
    checklist.verify_item!(:application_complete, by: "clerk_reverify_auto_yes")
    checklist.verify_item!(:identity_verified, source: "manual")
    checklist.verify_item!(:insurance_verified, source: "manual")
    checklist.verify_item!(:residency_verified, source: "manual")
    checklist.verify_item!(:enrollment_verified, source: "manual")
    checklist.verify_item!(:clinical_necessity_documented, source: "manual")
  end

  def run_automatic_medicaid_yes!(referral)
    Corvid::AlternateResourceAutoVerification.new(adapter: medicaid_yes_recording_adapter).run(referral)
  end

  def medicaid_yes_recording_adapter
    recording_adapter(
      responses: {
        "medicaid" => {
          eligible: true,
          coverage_start: COVERAGE_START,
          coverage_end: COVERAGE_END
        }
      },
      default: { eligible: false }
    )
  end

  def confirm_remaining_not_enrolled!(referral, except:)
    referral.alternate_resource_checks.reload.each do |check|
      next if check.resource_type == except

      check.update!(status: "not_enrolled")
    end
  end

  def recording_adapter(responses: {}, default: { eligible: false })
    RecordingReverifyAutoYesAdapter.new(responses: responses, default: default)
  end

  class RecordingReverifyAutoYesAdapter
    attr_reader :calls

    def initialize(responses:, default:)
      @responses = responses
      @default = default
      @calls = []
    end

    def verify_eligibility(patient_identifier, resource_type)
      @calls << [ patient_identifier, resource_type ]
      handler = @responses[resource_type]
      return @default unless handler

      handler.respond_to?(:call) ? handler.call : handler
    end
  end
end
