# frozen_string_literal: true

require "test_helper"

CORVID_ARC_SABOTAGE_SAVE = Module.new do
  define_method(:save!) do |*args, **kwargs, &blk|
    sabotage_type = Thread.current[:corvid_arc_sabotage_type]
    if sabotage_type && resource_type == sabotage_type && status_changed?
      raise ActiveRecord::StatementInvalid, "simulated write failure"
    end

    super(*args, **kwargs, &blk)
  end
end

Corvid::AlternateResourceCheck.prepend(CORVID_ARC_SABOTAGE_SAVE)

class Corvid::AlternateResourceAutoVerificationTest < ActiveSupport::TestCase
  TENANT = "tnt_autoverify"
  FACILITY = "fac_autoverify"
  PATIENT = "pt_autoverify_1"

  test "AUTO_VERIFY_TYPES is frozen and lists the four adapter-backed payers" do
    expected = %w[medicare_a medicare_b medicaid private_insurance]
    assert_equal expected, Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES
    assert_predicate Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES, :frozen?
  end

  test "run creates twelve not_checked rows when none exist" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(default: nil)

      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      checks = Corvid::AlternateResourceCheck.where(prc_referral_id: referral.id)
      assert_equal 12, checks.count
      assert_equal Corvid::AlternateResourceCheck::RESOURCE_TYPES.sort,
        checks.map(&:resource_type).sort
      checks.each do |check|
        assert_equal "not_checked", check.status
      end
    end
  end

  test "run calls verify_eligibility only for AUTO_VERIFY_TYPES" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(default: { eligible: false })

      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      assert_equal Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES.sort,
        adapter.calls.map(&:last).sort
      adapter.calls.each do |patient, type|
        assert_equal PATIENT, patient
        refute_includes Corvid::AlternateResourceCheck::RESOURCE_TYPES - Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES, type
      end
    end
  end

  test "run records enrolled with coverage and auto verification fields" do
    with_tenant(TENANT) do
      referral = create_referral!
      start_date = Date.new(2025, 1, 1)
      end_date = Date.new(2025, 12, 31)
      adapter = recording_adapter(
        responses: {
          "private_insurance" => {
            eligible: true,
            policy_token: "POL-AUTO-001",
            coverage_start: start_date,
            coverage_end: end_date
          }
        },
        default: { eligible: false }
      )

      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      check = referral.alternate_resource_checks.find_by!(resource_type: "private_insurance")
      assert_equal "enrolled", check.status
      assert_equal "enrolled", check.auto_verification_result
      assert_equal "POL-AUTO-001", check.policy_token
      assert_equal start_date, check.coverage_start
      assert_equal end_date, check.coverage_end
      assert_not_nil check.checked_at
      assert_not_nil check.auto_verified_at
    end
  end

  test "run records an automatic not_enrolled suggestion without deciding status" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(default: { eligible: false })

      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      check = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
      assert_equal "not_checked", check.status
      assert_equal "not_enrolled", check.auto_verification_result
      assert_nil check.checked_at
      assert_not_nil check.auto_verified_at
      refute Corvid::AlternateResourceCheck.all_exhausted?(referral)
    end
  end

  test "run leaves status not_checked for unreadable adapter answer with not_verified result" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(
        responses: { "medicaid" => { eligible: nil } },
        default: { eligible: false }
      )

      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      check = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
      assert_equal "not_checked", check.status
      assert_equal "not_verified", check.auto_verification_result
      assert_nil check.checked_at
      assert_not_nil check.auto_verified_at
    end
  end

  test "run leaves not_checked when coverage_start is not a Date" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(
        responses: {
          "medicare_a" => { eligible: true, coverage_start: "2025-01-01", policy_token: "X" }
        },
        default: { eligible: false }
      )

      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      check = referral.alternate_resource_checks.find_by!(resource_type: "medicare_a")
      assert_equal "not_checked", check.status
      assert_equal "not_verified", check.auto_verification_result
      assert_nil check.checked_at
    end
  end

  test "one payer raising StandardError does not block other auto types" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(
        responses: {
          "medicare_a" => -> { raise StandardError, "clearinghouse down" }
        },
        default: { eligible: false }
      )

      assert_nothing_raised do
        Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)
      end

      medicare_a = referral.alternate_resource_checks.find_by!(resource_type: "medicare_a")
      assert_equal "not_checked", medicare_a.status
      assert_equal "not_verified", medicare_a.auto_verification_result

      medicare_b = referral.alternate_resource_checks.find_by!(resource_type: "medicare_b")
      assert_equal "not_checked", medicare_b.status
    end
  end

  test "adapter NotImplementedError for one payer does not stop the others and records not_verified" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(
        responses: {
          "medicare_a" => -> { raise NotImplementedError, "not wired" }
        },
        default: { eligible: false }
      )
      service = Corvid::AlternateResourceAutoVerification.new(adapter: adapter)

      assert_nothing_raised { service.run(referral) }

      assert_equal Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES.sort,
        adapter.calls.map(&:last).sort

      medicare_a = referral.alternate_resource_checks.find_by!(resource_type: "medicare_a")
      assert_equal "not_checked", medicare_a.status
      assert_equal "not_verified", medicare_a.auto_verification_result
      assert_nil medicare_a.checked_at
      assert_not_nil medicare_a.auto_verified_at

      %w[medicare_b medicaid private_insurance].each do |type|
        check = referral.alternate_resource_checks.find_by!(resource_type: type)
        assert_equal "not_checked", check.status
        assert_equal "not_enrolled", check.auto_verification_result
      end
    end
  end

  test "a failed answer write still records not_verified and leaves status not_checked" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(
        responses: {
          "medicare_a" => { eligible: true, policy_token: "AUTO-W" }
        },
        default: { eligible: false }
      )
      service = Corvid::AlternateResourceAutoVerification.new(adapter: adapter)

      Thread.current[:corvid_arc_sabotage_type] = "medicare_a"
      begin
        assert_nothing_raised { service.run(referral) }

        medicare_a = referral.alternate_resource_checks.find_by!(resource_type: "medicare_a")
        assert_equal "not_checked", medicare_a.status
        assert_nil medicare_a.checked_at
        refute_equal "AUTO-W", medicare_a.policy_token
        assert_equal "not_verified", medicare_a.auto_verification_result
        assert_not_nil medicare_a.auto_verified_at

        %w[medicare_b medicaid private_insurance].each do |type|
          check = referral.alternate_resource_checks.find_by!(resource_type: type)
          assert_equal "not_checked", check.status
          assert_equal "not_enrolled", check.auto_verification_result
        end
      ensure
        Thread.current[:corvid_arc_sabotage_type] = nil
      end
    end
  end

  test "adapter Timeout::Error is treated as not_verified without raising from run" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(
        responses: {
          "private_insurance" => -> { raise Timeout::Error, "timed out" }
        },
        default: { eligible: false }
      )

      assert_nothing_raised do
        Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)
      end

      check = referral.alternate_resource_checks.find_by!(resource_type: "private_insurance")
      assert_equal "not_checked", check.status
      assert_equal "not_verified", check.auto_verification_result
      assert_nil check.checked_at
    end
  end

  test "missing patient identifier makes no adapter calls and marks auto types not_verified" do
    with_tenant(TENANT) do
      referral = create_referral!
      referral.case.patient_identifier = nil
      adapter = recording_adapter(default: { eligible: true })

      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      assert_empty adapter.calls
      Corvid::AlternateResourceCheck::AUTO_VERIFY_TYPES.each do |type|
        check = referral.alternate_resource_checks.find_by!(resource_type: type)
        assert_equal "not_checked", check.status
        assert_equal "not_verified", check.auto_verification_result
        assert_nil check.checked_at
      end
    end
  end

  test "second run is idempotent for rows and adapter calls" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(default: { eligible: false })
      service = Corvid::AlternateResourceAutoVerification.new(adapter: adapter)

      service.run(referral)
      count_after_first = referral.alternate_resource_checks.count
      calls_after_first = adapter.calls.size

      service.run(referral)

      assert_equal count_after_first, referral.alternate_resource_checks.reload.count
      assert_equal calls_after_first, adapter.calls.size
    end
  end

  test "second run retries not_verified rows but skips rows with automatic not_enrolled result" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(
        responses: {
          "medicare_a" => -> { raise StandardError, "clearinghouse down" }
        },
        default: { eligible: false }
      )
      service = Corvid::AlternateResourceAutoVerification.new(adapter: adapter)

      service.run(referral)
      calls_by_type_after_first = adapter.calls.group_by(&:last).transform_values(&:count)

      service.run(referral)
      calls_by_type_after_second = adapter.calls.group_by(&:last).transform_values(&:count)

      assert_equal 1, calls_by_type_after_first["medicare_a"]
      assert_equal 2, calls_by_type_after_second["medicare_a"],
        "not_verified row should be asked again on second run"

      %w[medicare_b medicaid private_insurance].each do |type|
        assert_equal 1, calls_by_type_after_first[type]
        assert_equal 1, calls_by_type_after_second[type],
          "#{type} with automatic not_enrolled should not be re-asked"
      end
    end
  end

  test "technician entry made while the payer call is in flight is not overwritten" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(
        responses: {
          "medicare_a" => lambda {
            Corvid::AlternateResourceCheck.where(
              prc_referral_id: referral.id,
              resource_type: "medicare_a"
            ).update_all(status: "exhausted", checked_at: Time.current)
            { eligible: true, policy_token: "AUTO" }
          }
        },
        default: { eligible: false }
      )

      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      medicare_a = referral.alternate_resource_checks.find_by!(resource_type: "medicare_a")
      assert_equal "exhausted", medicare_a.status
      refute_equal "AUTO", medicare_a.policy_token
      assert_nil medicare_a.auto_verification_result

      %w[medicare_b medicaid private_insurance].each do |type|
        check = referral.alternate_resource_checks.find_by!(resource_type: type)
        assert_equal "not_checked", check.status
        assert_equal "not_enrolled", check.auto_verification_result
        assert_not_nil check.auto_verified_at
      end
    end
  end

  test "does not touch or call adapter for rows already answered by a technician" do
    with_tenant(TENANT) do
      referral = create_referral!
      prior = 2.days.ago.change(usec: 0)
      medicare_a = Corvid::AlternateResourceCheck.create!(
        prc_referral: referral,
        resource_type: "medicare_a",
        status: "enrolled",
        policy_token: "STAFF-POL",
        checked_at: prior
      )
      adapter = recording_adapter(default: { eligible: false })

      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      refute_includes adapter.calls.map(&:last), "medicare_a"
      medicare_a.reload
      assert_equal "enrolled", medicare_a.status
      assert_equal prior, medicare_a.checked_at
      assert_nil medicare_a.auto_verification_result
      assert_nil medicare_a.auto_verified_at
    end
  end

  test "technician override after automatic not_enrolled preserves auto_verification_result" do
    with_tenant(TENANT) do
      referral = create_referral!
      adapter = recording_adapter(default: { eligible: false })
      Corvid::AlternateResourceAutoVerification.new(adapter: adapter).run(referral)

      check = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
      assert_equal "not_checked", check.status
      assert_equal "not_enrolled", check.auto_verification_result

      check.update!(status: "enrolled", policy_token: "OVERRIDE-POL")

      check.reload
      assert_equal "enrolled", check.status
      assert_equal "not_enrolled", check.auto_verification_result
    end
  end

  test "auto_verification_result validation allows nil and known values only" do
    with_tenant(TENANT) do
      referral = create_referral!
      check = Corvid::AlternateResourceCheck.create!(
        prc_referral: referral,
        resource_type: "charity_care",
        status: "not_checked"
      )

      check.auto_verification_result = nil
      assert_predicate check, :valid?

      %w[enrolled not_enrolled not_verified].each do |value|
        check.auto_verification_result = value
        assert_predicate check, :valid?, "expected #{value} to be valid"
      end

      check.auto_verification_result = "exhausted"
      refute_predicate check, :valid?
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
      referral_identifier: "rf_autoverify_#{SecureRandom.hex(4)}",
      facility_identifier: FACILITY,
      status: "alternate_resource_review"
    )
  end

  def recording_adapter(responses: {}, default: { eligible: false })
    RecordingAutoVerifyAdapter.new(responses: responses, default: default)
  end

  class RecordingAutoVerifyAdapter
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
