# frozen_string_literal: true

require "minitest/autorun"
require "date"
require "corvid"
require "corvid/rcm"

# A Date carrying a day fraction is not a plain date: it compares as later
# than its own calendar day, so it must never decide an answer.
class Corvid::Rcm::FixtureEligibilityServiceDateTest < Minitest::Test
  FIXED_CLOCK = -> { Time.utc(2026, 9, 1, 12, 0, 0) }
  HALF_DAY = Rational(1, 2)

  def setup
    @client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: FIXED_CLOCK)
  end

  def check(member_identifier, service_date)
    @client.check_eligibility(
      Corvid::Rcm::EligibilityInquiry.new(
        patient_identifier: "PT-TOKEN-SYN-0001",
        payer_identifier: "PAYER-SYN-COMM",
        member_identifier: member_identifier,
        service_date: service_date
      )
    )
  end

  # MBR-INACTIVE-0002's plan ends 2025-12-31: noon that day is inside it.
  def test_a_fractional_date_on_the_inactive_plans_last_day_is_undetermined
    service_date = Date.new(2025, 12, 31) + HALF_DAY

    assert_instance_of Date, service_date
    assert_equal :undetermined, check("MBR-INACTIVE-0002", service_date).outcome
  end

  def test_a_fractional_date_after_the_inactive_plan_is_undetermined
    assert_equal :undetermined, check("MBR-INACTIVE-0002", Date.new(2026, 6, 15) + HALF_DAY).outcome
  end

  # MBR-ACTIVE-0001's plan runs 2026-01-01..2026-12-31.
  def test_a_fractional_date_inside_the_active_window_is_undetermined
    [ Date.new(2026, 1, 1), Date.new(2026, 6, 15), Date.new(2026, 12, 31) ].each do |day|
      service_date = day + HALF_DAY

      assert_equal :undetermined, check("MBR-ACTIVE-0001", service_date).outcome, service_date.inspect
    end
  end

  def test_the_plain_dates_still_answer
    assert_equal :active, check("MBR-ACTIVE-0001", Date.new(2026, 12, 31)).outcome
    assert_equal :inactive, check("MBR-INACTIVE-0002", Date.new(2026, 1, 1)).outcome
  end
end
