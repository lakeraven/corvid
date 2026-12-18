# frozen_string_literal: true

require "test_helper"

# Issue #926 (slice 2 of #188): an alternate resource check tells
# "not enrolled" (determined no) apart from "eligible but unenrolled"
# (positive, sourced, dated evidence of eligibility). Missing, stale,
# incomplete, or contradictory data is "could not determine".
class Corvid::AlternateResourceCheckEnrollmentDeterminationTest < ActiveSupport::TestCase
  TENANT = "tnt_test"
  NOW = "2025-06-15 12:00:00 UTC"
  DOS = Date.new(2025, 6, 15)
  EVIDENCE_DATE = Date.new(2025, 6, 10)
  EVIDENCE_COLUMNS = %i[
    eligibility_evidence_source eligibility_evidence_as_of eligibility_evidence_recorded_at
  ].freeze

  # ---------------------------------------------------------------------------
  # Constant and value object
  # ---------------------------------------------------------------------------

  test "ELIGIBILITY_EVIDENCE_SOURCES is the stated set and excludes inferred" do
    assert_equal %w[eligibility_response state_case_data registration staff_entry],
      Corvid::AlternateResourceCheck::ELIGIBILITY_EVIDENCE_SOURCES
    assert Corvid::AlternateResourceCheck::ELIGIBILITY_EVIDENCE_SOURCES.frozen?
    refute_includes Corvid::AlternateResourceCheck::ELIGIBILITY_EVIDENCE_SOURCES, "inferred"
  end

  test "determination is a frozen EnrollmentDetermination with the documented readers" do
    at_now do
      result = determine(create_check(status: "not_enrolled"))

      assert_instance_of Corvid::AlternateResourceCheck::EnrollmentDetermination, result
      assert result.frozen?
      %i[outcome reason evidence_source evidence_as_of determined?].each do |reader|
        assert_respond_to result, reader
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Step 1: not_checked / checking
  # ---------------------------------------------------------------------------

  test "not_checked is could_not_determine with reason not_checked" do
    at_now do
      check = create_check(status: "not_checked", checked_at: nil)
      assert_determination determine(check), :could_not_determine, :not_checked
    end
  end

  test "checking is could_not_determine with reason not_checked" do
    at_now do
      check = create_check(status: "checking", checked_at: nil)
      assert_determination determine(check), :could_not_determine, :not_checked
    end
  end

  test "not_checked with valid evidence is still could_not_determine not_checked" do
    at_now do
      check = put_evidence(create_check(status: "not_checked", checked_at: nil))
      assert_determination determine(check), :could_not_determine, :not_checked
    end
  end

  # ---------------------------------------------------------------------------
  # Step 2: pending_enrollment
  # ---------------------------------------------------------------------------

  test "pending_enrollment is could_not_determine with reason pending_enrollment" do
    at_now do
      check = create_check(status: "pending_enrollment")
      assert_determination determine(check), :could_not_determine, :pending_enrollment
    end
  end

  test "pending_enrollment wins over not_current and over valid evidence" do
    at_now do
      stale = create_check(status: "pending_enrollment", checked_at: 200.days.ago)
      assert_determination determine(stale), :could_not_determine, :pending_enrollment

      with_evidence = put_evidence(create_check(status: "pending_enrollment", resource_type: "medicaid"))
      assert_determination determine(with_evidence), :could_not_determine, :pending_enrollment
    end
  end

  # ---------------------------------------------------------------------------
  # Step 3: not current_for?
  # ---------------------------------------------------------------------------

  test "a stale not_enrolled row is could_not_determine not_current" do
    at_now do
      check = create_check(status: "not_enrolled", checked_at: 91.days.ago)
      assert_determination determine(check), :could_not_determine, :not_current
    end
  end

  test "a medicaid not_enrolled row older than 30 days is not_current" do
    at_now do
      check = create_check(status: "not_enrolled", resource_type: "medicaid", checked_at: 31.days.ago)
      assert_determination determine(check), :could_not_determine, :not_current
    end
  end

  test "a stale not_enrolled row with valid evidence is not_current and exposes no evidence" do
    at_now do
      check = put_evidence(create_check(status: "not_enrolled", checked_at: 91.days.ago))
      assert_determination determine(check), :could_not_determine, :not_current
    end
  end

  test "a row checked after as_of is not_current" do
    at_now do
      check = create_check(status: "not_enrolled", checked_at: 1.hour.ago)
      assert_determination determine(check, as_of: 2.hours.ago), :could_not_determine, :not_current
    end
  end

  test "a not_enrolled row with nil checked_at is not_current" do
    at_now do
      check = create_check(status: "not_enrolled", checked_at: nil)
      assert_nil check.reload.checked_at
      assert_determination determine(check), :could_not_determine, :not_current
    end
  end

  test "a not_enrolled row inside its own stored period is not_current" do
    at_now do
      check = create_check(
        status: "not_enrolled",
        coverage_start: Date.new(2025, 1, 1),
        coverage_end: Date.new(2025, 12, 31)
      )
      assert_determination determine(check), :could_not_determine, :not_current
    end
  end

  test "an exhausted or denied row whose benefit period ended before the date of service is not_current" do
    at_now do
      %w[exhausted denied].each do |status|
        check = create_check(
          status: status,
          coverage_start: Date.new(2025, 1, 1),
          coverage_end: Date.new(2025, 6, 10)
        )
        assert_determination determine(check), :could_not_determine, :not_current, msg: status
      end
    end
  end

  test "an enrolled row whose coverage does not cover the date of service is not_current" do
    at_now do
      check = create_check(
        status: "enrolled",
        coverage_start: Date.new(2025, 1, 1),
        coverage_end: Date.new(2025, 6, 1)
      )
      assert_determination determine(check), :could_not_determine, :not_current
    end
  end

  test "a stale enrolled row is not_current, not enrolled" do
    at_now do
      check = create_check(status: "enrolled", checked_at: 91.days.ago, coverage_start: Date.new(2025, 1, 1))
      assert_determination determine(check), :could_not_determine, :not_current
    end
  end

  # ---------------------------------------------------------------------------
  # Step 4: enrolled / coordinated
  # ---------------------------------------------------------------------------

  test "enrolled current for the date of service is enrolled" do
    at_now do
      check = create_check(status: "enrolled", coverage_start: Date.new(2025, 1, 1))
      assert_determination determine(check), :enrolled, :enrolled
    end
  end

  test "coordinated current for the date of service is enrolled" do
    at_now do
      check = create_check(status: "coordinated", coverage_start: Date.new(2025, 1, 1))
      assert_determination determine(check), :enrolled, :enrolled
    end
  end

  test "enrolled ignores complete evidence and exposes none" do
    at_now do
      check = put_evidence(create_check(status: "enrolled", coverage_start: Date.new(2025, 1, 1)))
      assert_determination determine(check), :enrolled, :enrolled
    end
  end

  test "enrolled and coordinated ignore incomplete evidence" do
    at_now do
      %w[enrolled coordinated].each do |status|
        check = Corvid::AlternateResourceCheck.new(
          resource_type: "private_insurance",
          status: status,
          checked_at: 1.day.ago,
          coverage_start: Date.new(2025, 1, 1),
          eligibility_evidence_source: "registration"
        )
        assert_determination determine(check), :enrolled, :enrolled, msg: status
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Step 5: exhausted
  # ---------------------------------------------------------------------------

  test "exhausted current for the date of service is exhausted" do
    at_now do
      check = create_check(status: "exhausted")
      assert_determination determine(check), :exhausted, :exhausted
    end
  end

  test "exhausted ignores complete and incomplete evidence" do
    at_now do
      complete = put_evidence(create_check(status: "exhausted"))
      assert_determination determine(complete), :exhausted, :exhausted

      incomplete = Corvid::AlternateResourceCheck.new(
        resource_type: "private_insurance",
        status: "exhausted",
        checked_at: 1.day.ago,
        eligibility_evidence_as_of: EVIDENCE_DATE
      )
      assert_determination determine(incomplete), :exhausted, :exhausted
    end
  end

  # ---------------------------------------------------------------------------
  # Step 6a: incomplete evidence (in-memory; no queries)
  # ---------------------------------------------------------------------------

  test "denied or not_enrolled with any but not all evidence columns is evidence_incomplete" do
    at_now do
      full = {
        eligibility_evidence_source: "eligibility_response",
        eligibility_evidence_as_of: EVIDENCE_DATE,
        eligibility_evidence_recorded_at: 1.hour.ago
      }
      partial_sets = [
        %i[eligibility_evidence_source],
        %i[eligibility_evidence_as_of],
        %i[eligibility_evidence_recorded_at],
        %i[eligibility_evidence_source eligibility_evidence_as_of],
        %i[eligibility_evidence_source eligibility_evidence_recorded_at],
        %i[eligibility_evidence_as_of eligibility_evidence_recorded_at]
      ]

      %w[denied not_enrolled].each do |status|
        partial_sets.each do |keys|
          check = Corvid::AlternateResourceCheck.new(
            resource_type: "private_insurance",
            status: status,
            checked_at: 1.day.ago,
            **full.slice(*keys)
          )
          result = nil
          statements = capture_sql { result = determine(check) }

          assert_empty statements, "#{status} #{keys.inspect} must not query"
          assert_determination result, :could_not_determine, :evidence_incomplete,
            msg: "#{status} #{keys.inspect}"
        end
      end
    end
  end

  test "incomplete evidence assigned to a persisted not_enrolled row is evidence_incomplete without saving" do
    at_now do
      check = create_check(status: "not_enrolled")
      check.assign_attributes(eligibility_evidence_source: "staff_entry")

      result = nil
      statements = capture_sql { result = determine(check) }

      assert_empty statements
      assert_determination result, :could_not_determine, :evidence_incomplete
      assert_nil check.reload.eligibility_evidence_source
    end
  end

  # ---------------------------------------------------------------------------
  # Step 6b: evidence recorded after as_of
  # ---------------------------------------------------------------------------

  test "evidence recorded after as_of is could_not_determine evidence_recorded_after_as_of" do
    at_now do
      check = put_evidence(create_check(status: "not_enrolled"), recorded_at: 1.hour.ago)
      assert_determination determine(check, as_of: 2.hours.ago),
        :could_not_determine, :evidence_recorded_after_as_of
    end
  end

  test "evidence recorded exactly at as_of counts" do
    at_now do
      as_of = 2.hours.ago
      check = put_evidence(create_check(status: "not_enrolled"), recorded_at: as_of)
      assert_determination determine(check, as_of: as_of),
        :eligible_but_unenrolled, :eligibility_evidence,
        source: "eligibility_response", evidence_as_of: EVIDENCE_DATE
    end
  end

  test "denied with evidence recorded after as_of is evidence_recorded_after_as_of, not denied" do
    at_now do
      check = put_evidence(create_check(status: "denied"), recorded_at: 1.hour.ago)
      assert_determination determine(check, as_of: 2.hours.ago),
        :could_not_determine, :evidence_recorded_after_as_of
    end
  end

  # ---------------------------------------------------------------------------
  # Step 6c: evidence as_of date after the as_of date
  # ---------------------------------------------------------------------------

  test "evidence dated after the as_of date is evidence_recorded_after_as_of" do
    with_tenant(TENANT) do
      travel_to Time.zone.parse(NOW) do
        as_of = Time.zone.parse("2025-06-12 12:00:00 UTC")
        dos = Date.new(2025, 6, 12)
        check = create_check(status: "not_enrolled", checked_at: Time.zone.parse("2025-06-11 12:00:00 UTC"))
        put_evidence(
          check,
          as_of: Date.new(2025, 6, 13),
          recorded_at: Time.zone.parse("2025-06-11 13:00:00 UTC")
        )

        assert_determination determine(check, as_of: as_of, date_of_service: dos),
          :could_not_determine, :evidence_recorded_after_as_of
      end
    end
  end

  test "evidence dated on the as_of date counts" do
    at_now do
      check = put_evidence(create_check(status: "not_enrolled"), as_of: Date.current)
      assert_determination determine(check), :eligible_but_unenrolled, :eligibility_evidence,
        source: "eligibility_response", evidence_as_of: Date.current
    end
  end

  # ---------------------------------------------------------------------------
  # Step 6d: stale evidence
  # ---------------------------------------------------------------------------

  test "private_insurance evidence older than 90 days is evidence_stale" do
    at_now do
      check = put_evidence(create_check(status: "not_enrolled"), as_of: Date.current - 91)
      assert_determination determine(check), :could_not_determine, :evidence_stale
    end
  end

  test "private_insurance evidence exactly 90 days old is still fresh" do
    at_now do
      check = put_evidence(create_check(status: "not_enrolled"), as_of: Date.current - 90)
      assert_determination determine(check), :eligible_but_unenrolled, :eligibility_evidence,
        source: "eligibility_response", evidence_as_of: Date.current - 90
    end
  end

  test "medicaid evidence older than 30 days is evidence_stale and exactly 30 days is fresh" do
    at_now do
      stale = put_evidence(
        create_check(status: "not_enrolled", resource_type: "medicaid"),
        as_of: Date.current - 31
      )
      assert_determination determine(stale), :could_not_determine, :evidence_stale

      stale.update_columns(eligibility_evidence_as_of: Date.current - 30)
      assert_determination determine(stale.reload), :eligible_but_unenrolled, :eligibility_evidence,
        source: "eligibility_response", evidence_as_of: Date.current - 30
    end
  end

  test "evidence age is measured from as_of, not from today" do
    at_now do
      as_of = 10.days.ago
      as_of_date = as_of.in_time_zone.to_date
      check = create_check(status: "not_enrolled", checked_at: 11.days.ago)
      put_evidence(check, as_of: as_of_date - 90, recorded_at: 11.days.ago)

      assert_determination determine(check, as_of: as_of, date_of_service: as_of_date),
        :eligible_but_unenrolled, :eligibility_evidence,
        source: "eligibility_response", evidence_as_of: as_of_date - 90

      check.update_columns(eligibility_evidence_as_of: as_of_date - 91)
      assert_determination determine(check.reload, as_of: as_of, date_of_service: as_of_date),
        :could_not_determine, :evidence_stale
    end
  end

  test "evidence staleness follows the configured max age for the resource type" do
    with_tenant(TENANT) do
      Corvid.configure { |c| c.alternate_resource_check_max_age = { "private_insurance" => 10.days } }

      travel_to Time.zone.parse(NOW) do
        check = put_evidence(create_check(status: "not_enrolled"), as_of: Date.current - 11)
        assert_determination determine(check), :could_not_determine, :evidence_stale

        check.update_columns(eligibility_evidence_as_of: Date.current - 10)
        assert_determination determine(check.reload), :eligible_but_unenrolled, :eligibility_evidence,
          source: "eligibility_response", evidence_as_of: Date.current - 10
      end
    ensure
      Corvid.reset_configuration!
    end
  end

  test "denied with stale evidence is evidence_stale" do
    at_now do
      check = put_evidence(create_check(status: "denied"), as_of: Date.current - 91)
      assert_determination determine(check), :could_not_determine, :evidence_stale
    end
  end

  # ---------------------------------------------------------------------------
  # Step 6d': evidence older than the current answer (amendment round 1)
  # A payer answer checked after the evidence was recorded supersedes it.
  # ---------------------------------------------------------------------------

  test "verify! history: evidence recorded before the latest not_enrolled answer is evidence_predates_check" do
    with_tenant(TENANT) do
      check = nil
      travel_to Time.zone.parse("2025-06-01 12:00:00 UTC") do
        check = create_check(status: "not_enrolled")
        check.record_eligibility_evidence!(source: :registration, as_of: Date.new(2025, 6, 1))
      end

      with_verify_eligibility_responses(
        { eligible: true, coverage_start: Date.new(2025, 6, 5) },
        { eligible: false }
      ) do
        travel_to Time.zone.parse("2025-06-05 12:00:00 UTC") do
          assert check.verify!
          assert_equal "enrolled", check.reload.status
        end

        travel_to Time.zone.parse("2025-06-14 12:00:00 UTC") do
          assert check.verify!
          check.reload
          assert_equal "not_enrolled", check.status
          assert_equal Time.current, check.checked_at
        end
      end

      travel_to Time.zone.parse(NOW) do
        assert_determination determine(check.reload), :could_not_determine, :evidence_predates_check

        check.record_eligibility_evidence!(source: :registration, as_of: Date.new(2025, 6, 15))
        assert_determination determine(check.reload), :eligible_but_unenrolled, :eligibility_evidence,
          source: "registration", evidence_as_of: Date.new(2025, 6, 15)
      end
    end
  end

  test "evidence recorded on an enrolled row, then verify! eligible false, is evidence_predates_check" do
    with_tenant(TENANT) do
      check = nil
      travel_to Time.zone.parse("2025-06-10 12:00:00 UTC") do
        check = create_check(status: "enrolled", coverage_start: Date.new(2025, 6, 1))
        check.record_eligibility_evidence!(source: "staff_entry", as_of: Date.new(2025, 6, 10))
      end

      with_verify_eligibility_responses({ eligible: false }) do
        travel_to Time.zone.parse("2025-06-12 12:00:00 UTC") do
          assert check.verify!
          assert_equal "not_enrolled", check.reload.status
        end
      end

      travel_to Time.zone.parse(NOW) do
        assert_determination determine(check.reload), :could_not_determine, :evidence_predates_check
      end
    end
  end

  test "not_enrolled checked after the evidence was recorded is evidence_predates_check" do
    at_now do
      check = put_evidence(create_check(status: "not_enrolled", checked_at: 1.day.ago), recorded_at: 2.days.ago)
      assert_determination determine(check), :could_not_determine, :evidence_predates_check
    end
  end

  test "evidence recorded exactly at checked_at does not predate the check" do
    at_now do
      checked_at = 1.day.ago
      check = put_evidence(create_check(status: "not_enrolled", checked_at: checked_at), recorded_at: checked_at)
      assert_determination determine(check), :eligible_but_unenrolled, :eligibility_evidence,
        source: "eligibility_response", evidence_as_of: EVIDENCE_DATE
    end
  end

  test "denied with evidence recorded before the check is could_not_determine" do
    at_now do
      check = put_evidence(create_check(status: "denied", checked_at: 1.day.ago), recorded_at: 2.days.ago)
      result = determine(check)

      assert_equal :could_not_determine, result.outcome
      assert_includes %i[evidence_predates_check evidence_contradicted], result.reason
      refute result.determined?
      assert_nil result.evidence_source
      assert_nil result.evidence_as_of
    end
  end

  test "evidence that is both stale and predating the check is evidence_stale" do
    at_now do
      check = put_evidence(
        create_check(status: "not_enrolled", checked_at: 1.day.ago),
        as_of: Date.current - 91,
        recorded_at: 2.days.ago
      )
      assert_determination determine(check), :could_not_determine, :evidence_stale
    end
  end

  # ---------------------------------------------------------------------------
  # Step 6e / 6f: denied
  # ---------------------------------------------------------------------------

  test "denied with valid evidence is could_not_determine evidence_contradicted" do
    at_now do
      check = put_evidence(create_check(status: "denied"))
      assert_determination determine(check), :could_not_determine, :evidence_contradicted
    end
  end

  test "denied without evidence is denied (determined no)" do
    at_now do
      check = create_check(status: "denied")
      assert_determination determine(check), :denied, :denied
    end
  end

  # ---------------------------------------------------------------------------
  # Step 6g / 6h: not_enrolled
  # ---------------------------------------------------------------------------

  test "not_enrolled with valid evidence from each accepted source is eligible_but_unenrolled" do
    at_now do
      Corvid::AlternateResourceCheck::ELIGIBILITY_EVIDENCE_SOURCES.each do |source|
        check = put_evidence(create_check(status: "not_enrolled"), source: source)
        assert_determination determine(check), :eligible_but_unenrolled, :eligibility_evidence,
          source: source, evidence_as_of: EVIDENCE_DATE, msg: source
      end
    end
  end

  test "not_enrolled without evidence is not_enrolled with reason no_eligibility_evidence" do
    at_now do
      check = create_check(status: "not_enrolled")
      assert_determination determine(check), :not_enrolled, :no_eligibility_evidence
    end
  end

  test "an in-memory not_enrolled row with an unaccepted source is never eligible_but_unenrolled" do
    at_now do
      check = Corvid::AlternateResourceCheck.new(
        resource_type: "private_insurance",
        status: "not_enrolled",
        checked_at: 1.day.ago,
        eligibility_evidence_source: "inferred",
        eligibility_evidence_as_of: EVIDENCE_DATE,
        eligibility_evidence_recorded_at: 1.hour.ago
      )
      refute_equal :eligible_but_unenrolled, determine(check).outcome
    end
  end

  # ---------------------------------------------------------------------------
  # Past as_of
  # ---------------------------------------------------------------------------

  test "past as_of: evidence recorded later is could_not_determine" do
    with_tenant(TENANT) do
      check = nil
      travel_to Time.zone.parse("2025-06-10 12:00:00 UTC") do
        check = create_check(status: "not_enrolled")
      end
      travel_to Time.zone.parse(NOW) do
        check.record_eligibility_evidence!(source: "state_case_data", as_of: Date.new(2025, 6, 9))

        past = Time.zone.parse("2025-06-12 12:00:00 UTC")
        assert_determination determine(check, as_of: past, date_of_service: Date.new(2025, 6, 12)),
          :could_not_determine, :evidence_recorded_after_as_of

        assert_determination determine(check), :eligible_but_unenrolled, :eligibility_evidence,
          source: "state_case_data", evidence_as_of: Date.new(2025, 6, 9)
      end
    end
  end

  test "past as_of: a not_enrolled row checked later is not_current" do
    at_now do
      check = create_check(status: "not_enrolled", checked_at: 1.day.ago)
      past = 3.days.ago
      assert_determination determine(check, as_of: past, date_of_service: past.to_date),
        :could_not_determine, :not_current
    end
  end

  # ---------------------------------------------------------------------------
  # Arguments
  # ---------------------------------------------------------------------------

  test "enrollment_determination rejects a non-Date date_of_service" do
    at_now do
      check = create_check(status: "not_enrolled")
      [ DateTime.new(2025, 6, 15), Time.current, "2025-06-15", nil ].each do |bad|
        assert_raises(ArgumentError, bad.inspect) do
          check.enrollment_determination(date_of_service: bad, as_of: Time.current)
        end
      end
    end
  end

  test "enrollment_determination rejects a non-Time as_of" do
    at_now do
      check = create_check(status: "not_enrolled")
      [ Date.current, "2025-06-15 12:00:00", nil ].each do |bad|
        assert_raises(ArgumentError, bad.inspect) do
          check.enrollment_determination(date_of_service: DOS, as_of: bad)
        end
      end
    end
  end

  test "enrollment_determination rejects bad arguments whatever the status" do
    at_now do
      check = create_check(status: "not_checked", checked_at: nil)
      assert_raises(ArgumentError) { check.enrollment_determination(date_of_service: "2025-06-15") }
      assert_raises(ArgumentError) { check.enrollment_determination(date_of_service: DOS, as_of: Date.current) }
    end
  end

  test "as_of defaults to Time.current" do
    at_now do
      check = put_evidence(create_check(status: "not_enrolled"))
      result = check.enrollment_determination(date_of_service: DOS)
      assert_determination result, :eligible_but_unenrolled, :eligibility_evidence,
        source: "eligibility_response", evidence_as_of: EVIDENCE_DATE
    end
  end

  # ---------------------------------------------------------------------------
  # No database writes
  # ---------------------------------------------------------------------------

  test "enrollment_determination performs no database writes" do
    at_now do
      rows = [
        put_evidence(create_check(status: "not_enrolled")),
        create_check(status: "not_enrolled", resource_type: "medicaid"),
        put_evidence(create_check(status: "denied", resource_type: "va_benefits")),
        create_check(status: "not_enrolled", resource_type: "state_program", checked_at: 91.days.ago),
        create_check(status: "not_checked", resource_type: "charity_care", checked_at: nil)
      ]
      before = rows.map { |row| row.reload.attributes }

      travel 1.hour
      statements = capture_sql do
        rows.each { |row| determine(row, as_of: Time.current) }
      end

      writes = statements.grep(/\A\s*(INSERT|UPDATE|DELETE)\b/i)
      assert_empty writes
      assert_equal before, rows.map { |row| row.reload.attributes }
      rows.each { |row| refute row.changed?, "#{row.resource_type} must not be dirtied" }
    end
  end

  # ---------------------------------------------------------------------------
  # record_eligibility_evidence!
  # ---------------------------------------------------------------------------

  test "record_eligibility_evidence! stores source, as_of, and recorded_at" do
    at_now do
      check = create_check(status: "not_enrolled")
      check.record_eligibility_evidence!(source: "registration", as_of: EVIDENCE_DATE)
      check.reload

      assert_equal "registration", check.eligibility_evidence_source
      assert_equal EVIDENCE_DATE, check.eligibility_evidence_as_of
      assert_equal Time.current, check.eligibility_evidence_recorded_at
      assert_determination determine(check), :eligible_but_unenrolled, :eligibility_evidence,
        source: "registration", evidence_as_of: EVIDENCE_DATE
    end
  end

  test "record_eligibility_evidence! accepts a Symbol and stores the string" do
    at_now do
      check = create_check(status: "not_enrolled")
      check.record_eligibility_evidence!(source: :staff_entry, as_of: EVIDENCE_DATE)

      assert_equal "staff_entry", check.reload.eligibility_evidence_source
    end
  end

  test "record_eligibility_evidence! accepts as_of equal to Date.current" do
    at_now do
      check = create_check(status: "not_enrolled")
      check.record_eligibility_evidence!(source: "eligibility_response", as_of: Date.current)

      assert_equal Date.current, check.reload.eligibility_evidence_as_of
    end
  end

  test "record_eligibility_evidence! does not change status or checked_at" do
    at_now do
      checked_at = 2.days.ago
      check = create_check(status: "not_enrolled", checked_at: checked_at)
      travel 1.hour
      check.record_eligibility_evidence!(source: "eligibility_response", as_of: EVIDENCE_DATE)
      check.reload

      assert_equal "not_enrolled", check.status
      assert_equal checked_at, check.checked_at
      assert_equal Time.current, check.eligibility_evidence_recorded_at
    end
  end

  test "record_eligibility_evidence! replaces earlier evidence" do
    at_now do
      check = create_check(status: "not_enrolled")
      check.record_eligibility_evidence!(source: "registration", as_of: Date.new(2025, 6, 1))
      travel 1.hour
      check.record_eligibility_evidence!(source: "state_case_data", as_of: EVIDENCE_DATE)
      check.reload

      assert_equal "state_case_data", check.eligibility_evidence_source
      assert_equal EVIDENCE_DATE, check.eligibility_evidence_as_of
      assert_equal Time.current, check.eligibility_evidence_recorded_at
    end
  end

  test "record_eligibility_evidence! rejects a source outside the set and saves nothing" do
    at_now do
      check = create_check(status: "not_enrolled")
      [ "inferred", "unknown", "", nil, 1, :inferred, [ "registration" ] ].each do |bad|
        assert_raises(ArgumentError, bad.inspect) do
          check.record_eligibility_evidence!(source: bad, as_of: EVIDENCE_DATE)
        end
        assert_no_evidence_stored check, bad.inspect
      end
    end
  end

  test "record_eligibility_evidence! rejects an as_of that is not exactly a Date and saves nothing" do
    at_now do
      check = create_check(status: "not_enrolled")
      [ DateTime.new(2025, 6, 10), Time.current, 1.day.ago, "2025-06-10", nil ].each do |bad|
        assert_raises(ArgumentError, bad.inspect) do
          check.record_eligibility_evidence!(source: "registration", as_of: bad)
        end
        assert_no_evidence_stored check, bad.inspect
      end
    end
  end

  test "record_eligibility_evidence! rejects a future as_of and saves nothing" do
    at_now do
      check = create_check(status: "not_enrolled")
      assert_raises(ArgumentError) do
        check.record_eligibility_evidence!(source: "registration", as_of: Date.current + 1)
      end
      assert_no_evidence_stored check
    end
  end

  test "a rejected recording leaves earlier evidence in place" do
    at_now do
      check = create_check(status: "not_enrolled")
      check.record_eligibility_evidence!(source: "registration", as_of: EVIDENCE_DATE)
      recorded_at = check.reload.eligibility_evidence_recorded_at

      travel 1.hour
      assert_raises(ArgumentError) { check.record_eligibility_evidence!(source: "inferred", as_of: EVIDENCE_DATE) }
      assert_raises(ArgumentError) { check.record_eligibility_evidence!(source: "registration", as_of: Date.current + 1) }
      check.reload

      assert_equal "registration", check.eligibility_evidence_source
      assert_equal EVIDENCE_DATE, check.eligibility_evidence_as_of
      assert_equal recorded_at, check.eligibility_evidence_recorded_at
    end
  end

  test "record_eligibility_evidence! with unsaved changes raises and saves nothing" do
    at_now do
      check = create_check(status: "not_checked", checked_at: nil)
      check.status = "enrolled"

      assert_raises(ArgumentError) do
        check.record_eligibility_evidence!(source: "registration", as_of: Date.current)
      end

      stored = Corvid::AlternateResourceCheck.find(check.id)
      assert_equal "not_checked", stored.status
      assert_nil stored.checked_at
      assert_no_evidence_stored stored
    end
  end

  test "record_eligibility_evidence! with unsaved changes leaves earlier evidence in place" do
    at_now do
      check = create_check(status: "not_enrolled")
      check.record_eligibility_evidence!(source: "registration", as_of: EVIDENCE_DATE)
      recorded_at = check.reload.eligibility_evidence_recorded_at

      travel 1.hour
      check.status = "denied"
      assert_raises(ArgumentError) do
        check.record_eligibility_evidence!(source: "state_case_data", as_of: Date.current)
      end

      stored = Corvid::AlternateResourceCheck.find(check.id)
      assert_equal "not_enrolled", stored.status
      assert_equal "registration", stored.eligibility_evidence_source
      assert_equal EVIDENCE_DATE, stored.eligibility_evidence_as_of
      assert_equal recorded_at, stored.eligibility_evidence_recorded_at
    end
  end

  test "record_eligibility_evidence! on a new record raises and saves nothing" do
    at_now do
      referral = create_referral
      check = Corvid::AlternateResourceCheck.new(
        prc_referral: referral, resource_type: "private_insurance", status: "not_enrolled", checked_at: 1.day.ago
      )

      assert_no_difference -> { Corvid::AlternateResourceCheck.count } do
        assert_raises(ArgumentError) do
          check.record_eligibility_evidence!(source: "registration", as_of: EVIDENCE_DATE)
        end
      end
      refute check.persisted?
    end
  end

  # ---------------------------------------------------------------------------
  # Model validation: all-or-none and source set
  # ---------------------------------------------------------------------------

  test "model is valid with all three evidence columns or none" do
    at_now do
      referral = create_referral
      none = Corvid::AlternateResourceCheck.new(prc_referral: referral, resource_type: "medicaid", status: "not_enrolled")
      assert none.valid?, none.errors.full_messages.inspect

      all = Corvid::AlternateResourceCheck.new(
        prc_referral: referral,
        resource_type: "va_benefits",
        status: "not_enrolled",
        eligibility_evidence_source: "eligibility_response",
        eligibility_evidence_as_of: EVIDENCE_DATE,
        eligibility_evidence_recorded_at: Time.current
      )
      assert all.valid?, all.errors.full_messages.inspect
    end
  end

  test "model is invalid with some but not all evidence columns" do
    at_now do
      referral = create_referral
      full = {
        eligibility_evidence_source: "eligibility_response",
        eligibility_evidence_as_of: EVIDENCE_DATE,
        eligibility_evidence_recorded_at: Time.current
      }
      [
        %i[eligibility_evidence_source],
        %i[eligibility_evidence_as_of],
        %i[eligibility_evidence_recorded_at],
        %i[eligibility_evidence_source eligibility_evidence_as_of],
        %i[eligibility_evidence_as_of eligibility_evidence_recorded_at]
      ].each do |keys|
        check = Corvid::AlternateResourceCheck.new(
          prc_referral: referral, resource_type: "medicaid", status: "not_enrolled", **full.slice(*keys)
        )
        refute check.valid?, keys.inspect
      end
    end
  end

  test "model is invalid with a source outside the set" do
    at_now do
      %w[inferred unknown].each do |source|
        check = Corvid::AlternateResourceCheck.new(
          prc_referral: create_referral,
          resource_type: "medicaid",
          status: "not_enrolled",
          eligibility_evidence_source: source,
          eligibility_evidence_as_of: EVIDENCE_DATE,
          eligibility_evidence_recorded_at: Time.current
        )
        refute check.valid?, source
        assert check.errors[:eligibility_evidence_source].any?, source
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Postgres check constraints
  # ---------------------------------------------------------------------------

  test "database rejects any single evidence column alone" do
    at_now do
      check = create_check(status: "not_enrolled")
      assert_db_rejects check, eligibility_evidence_source: "registration"
      assert_db_rejects check, eligibility_evidence_as_of: EVIDENCE_DATE
      assert_db_rejects check, eligibility_evidence_recorded_at: Time.current
      assert_no_evidence_stored check
    end
  end

  test "database rejects two of three evidence columns" do
    at_now do
      check = create_check(status: "not_enrolled")
      assert_db_rejects check, eligibility_evidence_source: "registration", eligibility_evidence_as_of: EVIDENCE_DATE
      assert_db_rejects check, eligibility_evidence_as_of: EVIDENCE_DATE, eligibility_evidence_recorded_at: Time.current
      assert_no_evidence_stored check
    end
  end

  test "database rejects a source outside the set" do
    at_now do
      check = create_check(status: "not_enrolled")
      %w[inferred unknown].each do |source|
        assert_db_rejects check,
          eligibility_evidence_source: source,
          eligibility_evidence_as_of: EVIDENCE_DATE,
          eligibility_evidence_recorded_at: Time.current
      end
      assert_no_evidence_stored check
    end
  end

  test "database accepts all three evidence columns together and clearing all three" do
    at_now do
      check = put_evidence(create_check(status: "not_enrolled"))
      assert_equal "eligibility_response", check.reload.eligibility_evidence_source

      check.update_columns(
        eligibility_evidence_source: nil,
        eligibility_evidence_as_of: nil,
        eligibility_evidence_recorded_at: nil
      )
      assert_no_evidence_stored check
    end
  end

  # ---------------------------------------------------------------------------
  # Existing behaviour unchanged
  # ---------------------------------------------------------------------------

  test "all_exhausted? on twelve current not_enrolled rows without evidence is still true" do
    at_now do
      referral = create_referral
      Corvid::AlternateResourceCheck::RESOURCE_TYPES.each do |type|
        create_check(status: "not_enrolled", resource_type: type, referral: referral)
      end

      assert Corvid::AlternateResourceCheck.all_exhausted?(referral, date_of_service: DOS)
      refute Corvid::AlternateResourceCheck.any_pending?(referral, date_of_service: DOS)
      refute Corvid::AlternateResourceCheck.any_pending?(referral)
    end
  end

  test "current_for? on a not_enrolled row is unchanged by recorded evidence" do
    at_now do
      check = create_check(status: "not_enrolled")
      assert check.current_for?(DOS)

      check.record_eligibility_evidence!(source: "registration", as_of: EVIDENCE_DATE)
      assert check.reload.current_for?(DOS)
      assert check.exhausted_or_unavailable?
    end
  end

  # ---------------------------------------------------------------------------
  # Amendment round 2, item 1: seed_from_previous! carries evidence
  # Seeding copies the three evidence columns unchanged with status and
  # policy_token, so a new referral never turns held evidence into a
  # determined no. checked_at and coverage dates are still not copied.
  # ---------------------------------------------------------------------------

  SEED_EVIDENCE_AT = "2025-06-01 12:00:00 UTC"
  SEED_AT = "2025-06-03 12:00:00 UTC"

  test "seed_from_previous! copies the three evidence columns unchanged" do
    with_tenant(TENANT) do
      previous, = seeded_previous_with_medicaid_evidence
      new_referral = create_referral
      travel_to(Time.zone.parse(SEED_AT)) do
        Corvid::AlternateResourceCheck.seed_from_previous!(new_referral, previous)
      end

      prev_row = previous.alternate_resource_checks.find_by!(resource_type: "medicaid")
      seeded = new_referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
      assert_equal "state_case_data", seeded.eligibility_evidence_source
      EVIDENCE_COLUMNS.each do |column|
        refute_nil prev_row.public_send(column), "#{column} on the previous row"
        assert_equal prev_row.public_send(column), seeded.public_send(column), column.to_s
      end
      assert_equal Date.new(2025, 6, 1), seeded.eligibility_evidence_as_of
      assert_equal Time.zone.parse(SEED_EVIDENCE_AT), seeded.eligibility_evidence_recorded_at
    end
  end

  test "a seeded row carrying evidence is could_not_determine / not_current before verify" do
    with_tenant(TENANT) do
      previous, = seeded_previous_with_medicaid_evidence
      new_referral = create_referral
      travel_to(Time.zone.parse(SEED_AT)) do
        Corvid::AlternateResourceCheck.seed_from_previous!(new_referral, previous)
        seeded = new_referral.alternate_resource_checks.find_by!(resource_type: "medicaid")

        assert_nil seeded.checked_at
        assert_equal "state_case_data", seeded.eligibility_evidence_source
        assert_determination determine(seeded), :could_not_determine, :not_current
      end
    end
  end

  test "reproduced: seeded evidence then verify! eligible false is evidence_predates_check, never not_enrolled" do
    with_tenant(TENANT) do
      previous, = seeded_previous_with_medicaid_evidence
      new_referral = create_referral

      travel_to(Time.zone.parse(SEED_AT)) do
        Corvid::AlternateResourceCheck.seed_from_previous!(new_referral, previous)
        seeded = new_referral.alternate_resource_checks.find_by!(resource_type: "medicaid")

        with_verify_eligibility_responses({ eligible: false }) do
          assert seeded.verify!
        end
        seeded.reload
        assert_equal "not_enrolled", seeded.status
        assert_equal Time.current, seeded.checked_at

        result = determine(seeded)
        refute_equal :not_enrolled, result.outcome, "held evidence must not become a determined no"
        assert_determination result, :could_not_determine, :evidence_predates_check
      end

      travel_to(Time.zone.parse(NOW)) do
        seeded = new_referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
        assert_determination determine(seeded), :could_not_determine, :evidence_predates_check
      end
    end
  end

  test "a previous row without evidence seeds none, and verify! eligible false is not_enrolled" do
    with_tenant(TENANT) do
      previous = create_referral
      travel_to(Time.zone.parse(SEED_EVIDENCE_AT)) do
        create_check(status: "not_enrolled", resource_type: "medicaid", referral: previous)
      end
      new_referral = create_referral

      travel_to(Time.zone.parse(SEED_AT)) do
        Corvid::AlternateResourceCheck.seed_from_previous!(new_referral, previous)
        seeded = new_referral.alternate_resource_checks.find_by!(resource_type: "medicaid")
        assert_no_evidence_stored(seeded, "seeded from a row without evidence")

        with_verify_eligibility_responses({ eligible: false }) do
          assert seeded.verify!
        end
        assert_determination determine(seeded.reload), :not_enrolled, :no_eligibility_evidence
      end
    end
  end

  test "seed_from_previous! otherwise behaves as before when evidence is present" do
    with_tenant(TENANT) do
      previous, = seeded_previous_with_medicaid_evidence
      travel_to(Time.zone.parse(SEED_EVIDENCE_AT)) do
        create_check(
          status: "coordinated", resource_type: "private_insurance", referral: previous,
          policy_token: "tok-test-926", coverage_start: Date.new(2025, 1, 1),
          coverage_end: Date.new(2025, 12, 31), renewal_date: Date.new(2025, 12, 31)
        )
        create_check(status: "denied", resource_type: "va_benefits", referral: previous)
      end
      new_referral = create_referral

      travel_to(Time.zone.parse(SEED_AT)) do
        Corvid::AlternateResourceCheck.seed_from_previous!(new_referral, previous)
      end
      seeded = new_referral.alternate_resource_checks.reload.index_by(&:resource_type)

      assert_equal %w[medicaid private_insurance va_benefits], seeded.keys.sort
      assert_equal "not_enrolled", seeded["medicaid"].status
      assert_equal "enrolled", seeded["private_insurance"].status, "coordinated seeds as enrolled"
      assert_equal "denied", seeded["va_benefits"].status
      assert_equal "tok-test-926", seeded["private_insurance"].policy_token
      seeded.each_value do |row|
        assert_nil row.checked_at, "#{row.resource_type}: checked_at"
        assert_nil row.coverage_start, "#{row.resource_type}: coverage_start"
        assert_nil row.coverage_end, "#{row.resource_type}: coverage_end"
        assert_nil row.renewal_date, "#{row.resource_type}: renewal_date"
      end
      assert_no_evidence_stored(seeded["private_insurance"], "no evidence on the previous row")
      assert_no_evidence_stored(seeded["va_benefits"], "no evidence on the previous row")
    end
  end

  # ---------------------------------------------------------------------------
  # Amendment round 2, item 2: the determination does not share the record's
  # mutable evidence_source String.
  # ---------------------------------------------------------------------------

  test "eligible_but_unenrolled evidence_source is frozen and not the record's String" do
    at_now do
      check = create_check(status: "not_enrolled")
      check.record_eligibility_evidence!(source: "registration", as_of: EVIDENCE_DATE)
      check.reload

      det = determine(check)
      assert_determination det, :eligible_but_unenrolled, :eligibility_evidence,
        source: "registration", evidence_as_of: EVIDENCE_DATE
      assert det.evidence_source.frozen?, "evidence_source must be frozen"
      refute_same check.eligibility_evidence_source, det.evidence_source

      assert_raises(FrozenError) { det.evidence_source << "-x" }
      assert_raises(FrozenError) { det.evidence_source.replace("staff_entry") }
      assert_raises(FrozenError) { det.evidence_source.upcase! }
      assert_equal "registration", check.eligibility_evidence_source
      refute check.changed?, "the record must not be dirtied through the determination"
      assert_equal "registration", check.reload.eligibility_evidence_source
    end
  end

  # ---------------------------------------------------------------------------
  # Amendment round 2, item 3: as_of converts to a date in Time.zone, not UTC.
  # ---------------------------------------------------------------------------

  # 2025-06-14 23:30 UTC is 2025-06-15 11:30 in Pacific/Auckland (UTC+12).
  ZONE_AS_OF = Time.utc(2025, 6, 14, 23, 30)
  ZONE_DOS = Date.new(2025, 6, 15)

  test "step 6c uses the as_of date in Time.zone: Auckland date allows evidence dated that day" do
    at_now do
      check = zoned_current_check("private_insurance", evidence_as_of: Date.new(2025, 6, 15))

      Time.use_zone("Pacific/Auckland") do
        assert_equal Date.new(2025, 6, 15), ZONE_AS_OF.in_time_zone.to_date
        assert_determination determine(check, as_of: ZONE_AS_OF, date_of_service: ZONE_DOS),
          :eligible_but_unenrolled, :eligibility_evidence,
          source: "eligibility_response", evidence_as_of: Date.new(2025, 6, 15), msg: "Auckland"
      end

      Time.use_zone("UTC") do
        assert_determination determine(check, as_of: ZONE_AS_OF, date_of_service: ZONE_DOS),
          :could_not_determine, :evidence_recorded_after_as_of, msg: "UTC"
      end
    end
  end

  test "step 6d boundary uses the as_of date in Time.zone: 30 days before the Auckland date is fresh" do
    at_now do
      Time.use_zone("Pacific/Auckland") do
        boundary = Date.new(2025, 6, 15) - 30
        fresh = zoned_current_check("medicaid", evidence_as_of: boundary)
        assert_determination determine(fresh, as_of: ZONE_AS_OF, date_of_service: ZONE_DOS),
          :eligible_but_unenrolled, :eligibility_evidence,
          source: "eligibility_response", evidence_as_of: boundary, msg: "at the Auckland boundary"

        older = zoned_current_check("medicaid", evidence_as_of: boundary - 1)
        assert_determination determine(older, as_of: ZONE_AS_OF, date_of_service: ZONE_DOS),
          :could_not_determine, :evidence_stale, msg: "one day past the Auckland boundary"
      end
    end
  end

  private

  # A previous referral whose medicaid row was not_enrolled with evidence
  # recorded on 2025-06-01 from state case data.
  def seeded_previous_with_medicaid_evidence
    previous = create_referral
    row = nil
    travel_to(Time.zone.parse(SEED_EVIDENCE_AT)) do
      row = create_check(status: "not_enrolled", resource_type: "medicaid", referral: previous)
      row.record_eligibility_evidence!(source: :state_case_data, as_of: Date.new(2025, 6, 1))
    end
    [ previous, row ]
  end

  # Current at ZONE_AS_OF: checked before it, evidence recorded after the
  # check and before ZONE_AS_OF.
  def zoned_current_check(resource_type, evidence_as_of:)
    check = create_check(
      status: "not_enrolled", resource_type: resource_type,
      checked_at: Time.utc(2025, 6, 14, 22, 0)
    )
    put_evidence(check, as_of: evidence_as_of, recorded_at: Time.utc(2025, 6, 14, 23, 0))
  end

  def at_now(&block)
    with_tenant(TENANT) { travel_to(Time.zone.parse(NOW), &block) }
  end

  def create_referral
    kase = Corvid::Case.create!(
      patient_identifier: "pt-test-926",
      lifecycle_status: "intake",
      facility_identifier: "fac_test"
    )
    Corvid::PrcReferral.create!(
      case: kase,
      referral_identifier: "rf_#{SecureRandom.hex(4)}",
      facility_identifier: "fac_test"
    )
  end

  def create_check(status:, resource_type: "private_insurance", checked_at: 1.day.ago, referral: nil, **attrs)
    Corvid::AlternateResourceCheck.create!(
      prc_referral: referral || create_referral,
      resource_type: resource_type,
      status: status,
      checked_at: checked_at,
      **attrs
    )
  end

  # Writes all three evidence columns directly, bypassing the recorder.
  def put_evidence(check, source: "eligibility_response", as_of: EVIDENCE_DATE, recorded_at: 1.hour.ago)
    check.update_columns(
      eligibility_evidence_source: source,
      eligibility_evidence_as_of: as_of,
      eligibility_evidence_recorded_at: recorded_at
    )
    check
  end

  # Stubs Corvid.adapter.verify_eligibility to answer each response in turn,
  # as alternate_resource_check_verify_test.rb does, and removes the stub after.
  def with_verify_eligibility_responses(*responses)
    adapter = Corvid.adapter
    queue = responses.dup
    adapter.define_singleton_method(:verify_eligibility) { |_patient_identifier, _resource_type| queue.shift }
    yield
    assert_empty queue, "every stubbed verify_eligibility response must be used"
  ensure
    adapter.singleton_class.send(:remove_method, :verify_eligibility) if adapter&.singleton_methods&.include?(:verify_eligibility)
  end

  def determine(check, as_of: Time.current, date_of_service: DOS)
    check.enrollment_determination(date_of_service: date_of_service, as_of: as_of)
  end

  def assert_determination(result, outcome, reason, source: nil, evidence_as_of: nil, msg: nil)
    label = [ msg, "#{outcome}/#{reason}" ].compact.join(": ")
    assert_instance_of Corvid::AlternateResourceCheck::EnrollmentDetermination, result, label
    assert result.frozen?, "#{label}: determination must be frozen"
    assert_equal outcome, result.outcome, label
    assert_equal reason, result.reason, label
    assert_equal(outcome != :could_not_determine, result.determined?, "#{label}: determined?")

    if outcome == :eligible_but_unenrolled
      assert_equal source, result.evidence_source, label
      assert_instance_of Date, result.evidence_as_of, label
      assert_equal evidence_as_of, result.evidence_as_of, label
    else
      assert_nil result.evidence_source, "#{label}: evidence_source must be nil"
      assert_nil result.evidence_as_of, "#{label}: evidence_as_of must be nil"
    end
  end

  def assert_no_evidence_stored(check, msg = nil)
    check.reload
    EVIDENCE_COLUMNS.each do |column|
      assert_nil check.public_send(column), [ msg, column ].compact.join(": ")
    end
  end

  # update_columns skips validation, so this reaches the Postgres check.
  # The savepoint keeps the test transaction usable after the error.
  def assert_db_rejects(check, **columns)
    assert_raises(ActiveRecord::StatementInvalid, columns.keys.inspect) do
      Corvid::AlternateResourceCheck.transaction(requires_new: true) do
        check.update_columns(**columns)
      end
    end
  end

  def capture_sql
    statements = []
    callback = lambda do |event|
      name = event.payload[:name]
      next if name == "SCHEMA" || name == "TRANSACTION"

      statements << event.payload[:sql]
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    statements
  end
end
