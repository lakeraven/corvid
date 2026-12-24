# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"
require_relative "../../support/alternate_resource_check_builders"

class Corvid::AlternateResourceDeterminationTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  include AlternateResourceCheckBuilders

  TENANT = "tnt_staff_arc_det"
  FACILITY = "fac_test"
  PATIENT = "pt_staff_arc_001"
  RECORDER = "staff_rec_arc_001"

  setup do
    Corvid.adapter.reset! if Corvid.adapter.respond_to?(:reset!)
  end

  test "SOURCES lists staff-recorded payer contact channels" do
    assert_equal %w[payer_phone_call written_denial payer_portal], Corvid::AlternateResourceDetermination::SOURCES
  end

  test "record_staff_determination! persists determination and updates check as current unavailable answer" do
    with_tenant(TENANT) do
      check = medicaid_check(status: "not_checked")

      assert_difference -> { Corvid::AlternateResourceDetermination.count }, +1 do
        determination = check.record_staff_determination!(
          status: "not_enrolled",
          source: "payer_phone_call",
          recorded_by_identifier: RECORDER
        )
        assert_instance_of Corvid::AlternateResourceDetermination, determination
        assert_equal check, determination.alternate_resource_check
        assert_equal "not_enrolled", determination.status
        assert_equal "payer_phone_call", determination.source
        assert_equal RECORDER, determination.recorded_by_identifier
        assert_kind_of Time, determination.recorded_at
      end

      check.reload
      assert_equal "not_enrolled", check.status
      assert_equal check.checked_at, check.staff_determinations.last.recorded_at
      assert_nil check.coverage_start
      assert_nil check.coverage_end
      assert_nil check.renewal_date
      assert_nil check.policy_token
    end
  end

  test "record_staff_determination! denied stores denied on check" do
    with_tenant(TENANT) do
      check = medicaid_check(status: "not_checked")
      check.record_staff_determination!(
        status: "denied",
        source: "written_denial",
        recorded_by_identifier: RECORDER
      )
      check.reload
      assert check.denied?
    end
  end

  test "invalid status refuses and saves nothing" do
    with_tenant(TENANT) do
      check = medicaid_check(status: "not_checked")
      before = check.attributes.slice("status", "checked_at", "policy_token")

      assert_no_changes -> { Corvid::AlternateResourceDetermination.count } do
        error = assert_raises(ActiveRecord::RecordInvalid) do
          check.record_staff_determination!(
            status: "enrolled",
            source: "payer_portal",
            recorded_by_identifier: RECORDER
          )
        end
        assert_predicate error.record, :invalid?
      end

      check.reload
      assert_equal before, check.attributes.slice("status", "checked_at", "policy_token")
    end
  end

  test "missing blank or unknown source refuses and saves nothing" do
    with_tenant(TENANT) do
      %w[_blank_ payer_email].each do |source|
        check = medicaid_check(status: "not_checked")
        source_value = source == "_blank_" ? "" : source

        assert_no_changes -> { Corvid::AlternateResourceDetermination.count } do
          assert_raises(ActiveRecord::RecordInvalid) do
            check.record_staff_determination!(
              status: "not_enrolled",
              source: source_value,
              recorded_by_identifier: RECORDER
            )
          end
        end

        check.reload
        assert check.not_checked?
      end

      check = medicaid_check(status: "not_checked")
      assert_no_changes -> { Corvid::AlternateResourceDetermination.count } do
        assert_raises(ActiveRecord::RecordInvalid) do
          check.record_staff_determination!(
            status: "not_enrolled",
            source: nil,
            recorded_by_identifier: RECORDER
          )
        end
      end
    end
  end

  test "missing or blank recorded_by_identifier refuses and saves nothing" do
    with_tenant(TENANT) do
      [ nil, "" ].each do |recorder|
        check = medicaid_check(status: "not_checked")

        assert_no_changes -> { Corvid::AlternateResourceDetermination.count } do
          assert_raises(ActiveRecord::RecordInvalid) do
            check.record_staff_determination!(
              status: "not_enrolled",
              source: "payer_phone_call",
              recorded_by_identifier: recorder
            )
          end
        end

        check.reload
        assert check.not_checked?
      end
    end
  end

  test "active electronic coverage statuses refuse staff override and save nothing" do
    with_tenant(TENANT) do
      %w[enrolled pending_enrollment coordinated].each do |status|
        check = medicaid_check(status: status)
        stamp_alternate_resource_check_current!(check)
        before = check.attributes.slice("status", "checked_at", "policy_token")

        assert_no_changes -> { Corvid::AlternateResourceDetermination.count } do
          assert_raises(ArgumentError) do
            check.record_staff_determination!(
              status: "not_enrolled",
              source: "payer_phone_call",
              recorded_by_identifier: RECORDER
            )
          end
        end

        check.reload
        assert_equal before, check.attributes.slice("status", "checked_at", "policy_token")
      end
    end
  end

  test "saved determination rows are append-only" do
    with_tenant(TENANT) do
      check = medicaid_check(status: "not_checked")
      determination = check.record_staff_determination!(
        status: "not_enrolled",
        source: "payer_phone_call",
        recorded_by_identifier: RECORDER
      )

      assert_raises(ActiveRecord::ReadOnlyRecord) do
        determination.update!(source: "written_denial")
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        determination.destroy!
      end
      assert Corvid::AlternateResourceDetermination.exists?(determination.id)
    end
  end

  test "staff answer is current at exactly configured max age and stale one second later" do
    with_tenant(TENANT) do
      medicaid_max = Corvid.configuration.alternate_resource_check_max_age.fetch("medicaid")
      as_of = Time.zone.parse("2025-07-01 12:00:00 UTC")

      travel_to(as_of - medicaid_max) do
        check = medicaid_check(status: "not_checked")
        check.record_staff_determination!(
          status: "not_enrolled",
          source: "payer_phone_call",
          recorded_by_identifier: RECORDER
        )
        @boundary_check = check.reload
      end

      travel_to(as_of) do
        assert @boundary_check.current_for?(Date.current, as_of: as_of),
          "expected determination at exactly max age to be current"
        assert @boundary_check.exhausted_or_unavailable?
        referral = @boundary_check.prc_referral
        stamp_eleven_current_unavailable!(referral)
        assert referral.alternate_resources_exhausted?
      end

      travel_to(as_of + 1.second) do
        refute @boundary_check.current_for?(Date.current, as_of: Time.current)
        referral = @boundary_check.prc_referral
        stamp_eleven_current_unavailable!(referral)
        refute referral.alternate_resources_exhausted?
        assert_includes referral.authorization_blockers, "medicaid: not current"
      end
    end
  end

  test "verify! on stale instance after staff denied matches fresh verify! for ineligible answer" do
    with_tenant(TENANT) do
      coverage_start = 10.days.ago.to_date
      check = va_benefits_check(status: "not_enrolled")
      seed_adapter_patient(check)
      check.update!(coverage_start: coverage_start, checked_at: Time.current)

      refute check.current_for?(Date.current),
        "electronic not_enrolled inside its stored period must not be current"

      stale = Corvid::AlternateResourceCheck.find(check.id)
      Corvid::AlternateResourceCheck.find(check.id).record_staff_determination!(
        status: "denied",
        source: "written_denial",
        recorded_by_identifier: RECORDER
      )

      stub_verify_eligibility(eligible: false, coverage_start: coverage_start)
      assert stale.verify!

      reference = va_benefits_check(status: "not_enrolled")
      seed_adapter_patient(reference)
      reference.update!(coverage_start: coverage_start, checked_at: Time.current)
      Corvid::AlternateResourceCheck.find(reference.id).record_staff_determination!(
        status: "denied",
        source: "written_denial",
        recorded_by_identifier: RECORDER
      )
      fresh = Corvid::AlternateResourceCheck.find(reference.id)
      stub_verify_eligibility(eligible: false, coverage_start: coverage_start)
      assert fresh.verify!

      stale.reload
      fresh.reload

      assert_equal fresh.status, stale.status
      assert_equal fresh.coverage_start, stale.coverage_start
      assert_equal "not_enrolled", stale.status
      assert_equal coverage_start, stale.coverage_start
      refute stale.current_for?(Date.current)
    end
  end

  test "verify! on stale instance after staff not_enrolled supersedes with eligible answer" do
    with_tenant(TENANT) do
      check = va_benefits_check(status: "not_checked")
      seed_adapter_patient(check)

      stale = Corvid::AlternateResourceCheck.find(check.id)
      Corvid::AlternateResourceCheck.find(check.id).record_staff_determination!(
        status: "not_enrolled",
        source: "payer_portal",
        recorded_by_identifier: RECORDER
      )

      stub_verify_eligibility(eligible: true, policy_token: "POL-RACE-1")
      assert stale.verify!

      reference = va_benefits_check(status: "not_checked")
      seed_adapter_patient(reference)
      Corvid::AlternateResourceCheck.find(reference.id).record_staff_determination!(
        status: "not_enrolled",
        source: "payer_portal",
        recorded_by_identifier: RECORDER
      )
      fresh = Corvid::AlternateResourceCheck.find(reference.id)
      stub_verify_eligibility(eligible: true, policy_token: "POL-RACE-1")
      assert fresh.verify!

      stale.reload
      fresh.reload

      assert_equal fresh.status, stale.status
      assert_equal fresh.policy_token, stale.policy_token
      assert_equal "enrolled", stale.status
      assert_equal "POL-RACE-1", stale.policy_token
    end
  end

  test "saved determination rows reject public mutators with ReadOnlyRecord" do
    with_tenant(TENANT) do
      check = medicaid_check(status: "not_checked")
      determination = check.record_staff_determination!(
        status: "not_enrolled",
        source: "payer_phone_call",
        recorded_by_identifier: RECORDER
      )

      %i[destroy destroy!].each do |method|
        assert_raises(ActiveRecord::ReadOnlyRecord) { determination.public_send(method) }
      end

      assert_raises(ActiveRecord::ReadOnlyRecord) do
        determination.update(source: "written_denial")
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        determination.update!(source: "written_denial")
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        determination.update_column(:source, "written_denial")
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        determination.update_columns(source: "written_denial")
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) { determination.touch }
      assert Corvid::AlternateResourceDetermination.exists?(determination.id)
    end
  end

  test "eligible verify! supersedes staff answer but keeps determination history" do
    with_tenant(TENANT) do
      check = medicaid_check(status: "not_checked")
      seed_adapter_patient(check)
      check.record_staff_determination!(
        status: "not_enrolled",
        source: "payer_portal",
        recorded_by_identifier: RECORDER
      )
      determination_id = check.staff_determinations.pick(:id)

      stub_verify_eligibility(eligible: true, policy_token: "POL-STAFF-SUPERSEDE")
      assert check.verify!
      check.reload

      assert_equal "enrolled", check.status
      assert_equal "POL-STAFF-SUPERSEDE", check.policy_token
      assert Corvid::AlternateResourceDetermination.exists?(determination_id)
      refute check.prc_referral.alternate_resources_exhausted?
    end
  end

  test "verify! returning nil keeps staff answer in place" do
    with_tenant(TENANT) do
      check = medicaid_check(status: "not_checked")
      seed_adapter_patient(check)
      recorded_at = nil

      travel_to Time.zone.parse("2025-06-10 10:00:00 UTC") do
        check.record_staff_determination!(
          status: "denied",
          source: "written_denial",
          recorded_by_identifier: RECORDER
        )
        check.reload
        recorded_at = check.checked_at
      end

      Corvid.adapter.define_singleton_method(:verify_eligibility) { |_pid, _type| nil }
      refute check.verify!
      check.reload

      assert check.denied?
      assert_equal recorded_at, check.checked_at
      assert_equal 1, check.staff_determinations.count
    end
  end

  test "authorization_blockers strings never include determination source or recorder" do
    with_tenant(TENANT) do
      referral = referral_row
      create_all_determined_checks(referral)
      medicaid = referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
      medicaid.update_columns(status: "not_checked", checked_at: nil)
      medicaid.record_staff_determination!(
        status: "not_enrolled",
        source: "payer_phone_call",
        recorded_by_identifier: RECORDER
      )
      create_all_determined_checks(referral, "medicaid" => "not_enrolled")

      blockers = referral.authorization_blockers
      forbidden = Corvid::AlternateResourceDetermination::SOURCES + [ RECORDER ]
      blockers.each do |line|
        forbidden.each do |fragment|
          refute_includes line, fragment
        end
      end
    end
  end

  private

  def referral_row
    kase = create_case_row(patient_identifier: PATIENT, facility_identifier: FACILITY)
    create_prc_referral_row(
      kase: kase,
      referral_identifier: "rf_#{SecureRandom.hex(4)}",
      facility_identifier: FACILITY
    )
  end

  def medicaid_check(status:)
    referral = referral_row
    Corvid::AlternateResourceCheck.create!(
      prc_referral: referral,
      resource_type: "medicaid",
      status: status
    )
  end

  def va_benefits_check(status:)
    referral = referral_row
    Corvid::AlternateResourceCheck.create!(
      prc_referral: referral,
      resource_type: "va_benefits",
      status: status
    )
  end

  def seed_adapter_patient(check)
    Corvid.adapter.add_patient(
      check.prc_referral.case.patient_identifier,
      display_name: "TEST,PATIENT STAFF ARC",
      dob: Date.new(1990, 1, 1),
      sex: "F",
      ssn_last4: "0000"
    )
  end

  def stub_verify_eligibility(eligible:, policy_token: nil, coverage_start: nil)
    response = { eligible: eligible }
    response[:policy_token] = policy_token if policy_token
    response[:coverage_start] = coverage_start if coverage_start
    Corvid.adapter.define_singleton_method(:verify_eligibility) { |_pid, _type| response }
  end

  def stamp_eleven_current_unavailable!(referral)
    (Corvid::AlternateResourceCheck::RESOURCE_TYPES - %w[medicaid]).each do |type|
      check = referral.alternate_resource_checks.find_or_create_by!(resource_type: type)
      check.update!(status: "not_enrolled")
      stamp_alternate_resource_check_current!(check)
    end
    referral.alternate_resource_checks.reload
  end
end
