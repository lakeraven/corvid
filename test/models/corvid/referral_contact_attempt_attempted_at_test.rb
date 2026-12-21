# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

# corvid#976: attempted_at accepts only an ISO 8601 timestamp with a time zone
# or a Time object. Anything else (non-finite, date-only, ambiguous or locale
# formats, a zoneless timestamp) is a validation error on :attempted_at, never
# a guess and never stored. A refused attempt leaves the referral's count and
# latest outcome untouched.
class Corvid::ReferralContactAttemptAttemptedAtTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT = "tnt_976_at"
  FACILITY = "fac_976_at"
  STAFF = "staff_976_at"
  NOW = Time.utc(2026, 6, 10, 12, 0, 0)

  REFUSED = [
    "infinity", "-infinity", "2026-03-04", "03/04/2026", "3/4/2026", "04.03.2026",
    "March 4, 2026", "15:00", "2026-03-04T10:15:00"
  ].freeze

  def build_referral
    kase = create_case_record(patient_identifier: "pt_976_at", facility_identifier: FACILITY)
    create_referral_record(kase: kase, referral_identifier: "rf_976_at", facility_identifier: FACILITY)
  end

  def attrs(referral, at, outcome: "not_reached")
    { prc_referral: referral, facility_identifier: FACILITY, attempted_at: at, channel: "phone",
      outcome: outcome, confirmed_by_identifier: STAFF }
  end

  def refused?(referral, at)
    attempt = Corvid::ReferralContactAttempt.new(attrs(referral, at))
    saved = attempt.save
    [ saved, attempt.errors.key?(:attempted_at) ]
  end

  REFUSED.each do |value|
    test "refuses attempted_at #{value.inspect} with an error on attempted_at and stores nothing" do
      with_tenant(TENANT) do
        referral = build_referral
        saved, flagged = refused?(referral, value)
        refute saved
        assert flagged, "expected an error on :attempted_at for #{value.inspect}"
        assert_equal 0, Corvid::ReferralContactAttempt.count
      end
    end
  end

  test "refuses a bare Date object" do
    with_tenant(TENANT) do
      referral = build_referral
      saved, flagged = refused?(referral, Date.new(2026, 3, 4))
      refute saved
      assert flagged
      assert_equal 0, Corvid::ReferralContactAttempt.count
    end
  end

  test "create! raises RecordInvalid for a refused value" do
    with_tenant(TENANT) do
      referral = build_referral
      error = assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::ReferralContactAttempt.create!(attrs(referral, "03/04/2026"))
      end
      assert error.record.errors.key?(:attempted_at)
      assert_equal 0, Corvid::ReferralContactAttempt.count
    end
  end

  test "accepts zoned ISO 8601 strings and Time objects" do
    with_tenant(TENANT) do
      travel_to(NOW) do
        referral = build_referral
        [ "2026-03-04T10:15:00-07:00", "2026-03-04T17:15:00Z", Time.utc(2026, 3, 4, 17, 15),
          Time.zone.local(2026, 3, 4, 9, 0), DateTime.new(2026, 3, 4, 9, 0, 0) ].each do |value|
          attempt = Corvid::ReferralContactAttempt.new(attrs(referral, value))
          assert attempt.save, "#{value.inspect}: #{attempt.errors.full_messages.inspect}"
        end
      end
    end
  end

  test "an offset ISO 8601 value is stored in UTC" do
    with_tenant(TENANT) do
      travel_to(NOW) do
        referral = build_referral
        attempt = Corvid::ReferralContactAttempt.create!(attrs(referral, "2026-03-04T10:15:00-07:00"))
        reloaded = Corvid::ReferralContactAttempt.find(attempt.id)
        assert_equal Time.utc(2026, 3, 4, 17, 15, 0), reloaded.attempted_at
        assert reloaded.attempted_at.utc?
        assert_equal "UTC", reloaded.attempted_at.time_zone.name if reloaded.attempted_at.respond_to?(:time_zone)
        raw = Corvid::ReferralContactAttempt.where(id: attempt.id).pick(:attempted_at)
        assert_equal Time.utc(2026, 3, 4, 17, 15, 0), raw
        assert_equal "2026-03-04 17:15:00 UTC", raw.utc.to_s
      end
    end
  end

  test "refuses a future attempted_at beyond tolerance, as a string or a Time" do
    with_tenant(TENANT) do
      travel_to(NOW) do
        referral = build_referral
        [ (NOW + 1.hour).iso8601, (NOW + 1.hour), "9999-12-31T00:00:00Z",
          (NOW + Corvid::ReferralContactAttempt::FUTURE_TOLERANCE + 1.minute).iso8601 ].each do |value|
          saved, flagged = refused?(referral, value)
          refute saved, "#{value.inspect} should be refused"
          assert flagged
        end
        assert_equal 0, Corvid::ReferralContactAttempt.count
      end
    end
  end

  test "accepts a value within the clock-skew tolerance" do
    with_tenant(TENANT) do
      travel_to(NOW) do
        referral = build_referral
        assert_equal 5.minutes, Corvid::ReferralContactAttempt::FUTURE_TOLERANCE
        attempt = Corvid::ReferralContactAttempt.new(attrs(referral, (NOW + 2.minutes).iso8601))
        assert attempt.save, attempt.errors.full_messages.inspect
      end
    end
  end

  [ "infinity", "03/04/2026", "9999-12-31T00:00:00Z" ].each do |value|
    test "a refused #{value.inspect} leaves the count and latest outcome unchanged" do
      with_tenant(TENANT) do
        travel_to(NOW) do
          referral = build_referral
          Corvid::ReferralContactAttempt.create!(attrs(referral, "2026-03-04T17:15:00Z", outcome: "reached"))
          assert_equal 1, referral.contact_attempt_count
          assert_equal "reached", referral.latest_contact_outcome

          attempt = Corvid::ReferralContactAttempt.new(attrs(referral, value, outcome: "wrong_number"))
          refute attempt.save
          assert attempt.errors.key?(:attempted_at)

          assert_equal 1, referral.contact_attempt_count
          assert_equal "reached", referral.latest_contact_outcome
          assert_equal 1, Corvid::ReferralContactAttempt.count
        end
      end
    end
  end

  # --- corvid#976 amendment: calendar-impossible dates and out-of-range offsets ---
  # The shape regex alone is not enough: the Rails cast rolls impossible dates
  # forward and drops an invalid offset, storing the wall time as UTC. Both
  # must be refused outright.

  IMPOSSIBLE_DATES = [
    "2026-02-30T10:00:00Z", "2026-04-31T10:00:00Z", "2025-02-29T10:00:00Z"
  ].freeze

  INVALID_OFFSETS = [
    "2026-03-04T10:15:00+99:99", "2026-03-04T10:15:00+25:00", "2026-03-04T10:15:00-07:60"
  ].freeze

  (IMPOSSIBLE_DATES + INVALID_OFFSETS).each do |value|
    test "refuses #{value.inspect} (impossible date or offset) with an error on attempted_at and stores nothing" do
      with_tenant(TENANT) do
        travel_to(NOW) do
          referral = build_referral
          saved, flagged = refused?(referral, value)
          refute saved, "#{value.inspect} must not be saved"
          assert flagged, "expected an error on :attempted_at for #{value.inspect}"
          assert_equal 0, Corvid::ReferralContactAttempt.count
        end
      end
    end

    test "a refused #{value.inspect} leaves the count and latest outcome unchanged" do
      with_tenant(TENANT) do
        travel_to(NOW) do
          referral = build_referral
          Corvid::ReferralContactAttempt.create!(attrs(referral, "2026-03-04T17:15:00Z", outcome: "reached"))

          attempt = Corvid::ReferralContactAttempt.new(attrs(referral, value, outcome: "wrong_number"))
          refute attempt.save
          assert attempt.errors.key?(:attempted_at)

          assert_equal 1, referral.contact_attempt_count
          assert_equal "reached", referral.latest_contact_outcome
          assert_equal 1, Corvid::ReferralContactAttempt.count
        end
      end
    end
  end

  test "accepts a leap-day date in a leap year and stores that date" do
    with_tenant(TENANT) do
      travel_to(NOW) do
        referral = build_referral
        attempt = Corvid::ReferralContactAttempt.create!(attrs(referral, "2024-02-29T10:00:00Z"))
        assert_equal Time.utc(2024, 2, 29, 10, 0, 0), Corvid::ReferralContactAttempt.find(attempt.id).attempted_at
      end
    end
  end

  {
    "2026-03-04T10:15:00+14:00" => Time.utc(2026, 3, 3, 20, 15, 0),
    "2026-03-04T10:15:00-12:00" => Time.utc(2026, 3, 4, 22, 15, 0),
    "2026-03-04T10:15:00+05:30" => Time.utc(2026, 3, 4, 4, 45, 0)
  }.each do |value, expected|
    test "accepts offset #{value.inspect} and stores the correct UTC instant" do
      with_tenant(TENANT) do
        travel_to(NOW) do
          referral = build_referral
          attempt = Corvid::ReferralContactAttempt.create!(attrs(referral, value))
          assert_equal expected, Corvid::ReferralContactAttempt.find(attempt.id).attempted_at
        end
      end
    end
  end
end
