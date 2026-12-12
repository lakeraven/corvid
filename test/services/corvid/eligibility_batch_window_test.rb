# frozen_string_literal: true

require "test_helper"

class Corvid::EligibilityBatchWindowTest < ActiveSupport::TestCase
  DENVER = "America/Denver"
  HONOLULU = "Pacific/Honolulu"
  SYDNEY = "Australia/Sydney"
  SYNTHETIC_PAYER_IDS = (1..20).map { |n| format("PAYER-SYN-%03d", n) }.freeze
  SYNTHETIC_PAYER_IDS_200 = (1..200).map { |n| format("PAYER-SYN-%04d", n) }.freeze
  SYNTHETIC_PAYER_IDS_2000 = (1..2000).map { |n| format("PAYER-SYN-%04d", n) }.freeze
  MONTHS_2027 = (1..12).map { |m| Date.new(2027, m, 1) }.freeze
  NEVER_DAY_ONE_ZONES = [ DENVER, HONOLULU, SYDNEY ].freeze
  MAXIMAL_VALID_WINDOW_CONFIGS = [
    { monthly_window_start_hour: 0, monthly_window_hours: 48 },
    { monthly_window_start_hour: 23, monthly_window_hours: 25, off_peak_stagger_hours: 24 }
  ].freeze
  NON_STRING_PAYER_IDS = [
    false, 0, 1.5, [], {}, [ nil ], :payer_syn_001, Object.new
  ].freeze

  # -- construction -----------------------------------------------------------

  test "new requires a valid time_zone name" do
    window = batch_window

    assert_instance_of Corvid::EligibilityBatchWindow, window
  end

  test "new accepts an ActiveSupport::TimeZone" do
    zone = ActiveSupport::TimeZone[DENVER]
    window = Corvid::EligibilityBatchWindow.new(time_zone: zone)

    assert_instance_of Corvid::EligibilityBatchWindow, window
  end

  test "new raises ArgumentError when time_zone is missing" do
    assert_raises(ArgumentError) { Corvid::EligibilityBatchWindow.new }
  end

  test "new raises ArgumentError when time_zone is nil" do
    assert_raises(ArgumentError) { Corvid::EligibilityBatchWindow.new(time_zone: nil) }
  end

  test "new raises ArgumentError for unknown time_zone" do
    assert_raises(ArgumentError) { batch_window(time_zone: "Not/A_Real_Zone") }
  end

  test "new raises ArgumentError when monthly_window_start_hour is outside 0..23" do
    assert_raises(ArgumentError) { batch_window(monthly_window_start_hour: -1) }
    assert_raises(ArgumentError) { batch_window(monthly_window_start_hour: 24) }
  end

  test "new raises ArgumentError for non-positive monthly_window_hours or slot_minutes" do
    assert_raises(ArgumentError) { batch_window(monthly_window_hours: 0) }
    assert_raises(ArgumentError) { batch_window(monthly_window_hours: -2) }
    assert_raises(ArgumentError) { batch_window(slot_minutes: 0) }
    assert_raises(ArgumentError) { batch_window(off_peak_stagger_hours: 0) }
  end

  test "new raises ArgumentError when slot_minutes does not divide window spans" do
    assert_raises(ArgumentError) { batch_window(monthly_window_hours: 30, slot_minutes: 7) }
    assert_raises(ArgumentError) { batch_window(off_peak_stagger_hours: 6, slot_minutes: 7) }
  end

  test "new rejects monthly window span that would extend past local day 4 midnight" do
    assert_raises(ArgumentError) { batch_window(monthly_window_start_hour: 18, monthly_window_hours: 31) }
    assert_raises(ArgumentError) { batch_window(monthly_window_hours: 720) }
  end

  test "new accepts monthly window span at the configured upper bound" do
    assert_nothing_raised { batch_window(monthly_window_start_hour: 0, monthly_window_hours: 48) }
  end

  test "new rejects off_peak_stagger_hours above twenty-four" do
    assert_raises(ArgumentError) { batch_window(off_peak_stagger_hours: 25) }
  end

  test "new accepts off_peak_stagger_hours at twenty-four when slot_minutes divides" do
    assert_nothing_raised { batch_window(off_peak_stagger_hours: 24) }
  end

  test "new raises ArgumentError for non-integer timing configuration" do
    assert_raises(ArgumentError) { batch_window(monthly_window_start_hour: "18") }
    assert_raises(ArgumentError) { batch_window(monthly_window_start_hour: 18.0) }
    assert_raises(ArgumentError) { batch_window(monthly_window_start_hour: true) }
    assert_raises(ArgumentError) { batch_window(monthly_window_hours: 30.0) }
    assert_raises(ArgumentError) { batch_window(slot_minutes: "30") }
    assert_raises(ArgumentError) { batch_window(off_peak_stagger_hours: 6.0) }
  end

  # -- peak_day? --------------------------------------------------------------

  test "peak_day? is true exactly on local day 1 of the month" do
    window = batch_window
    zone = ActiveSupport::TimeZone[DENVER]

    assert window.peak_day?(zone.local(2027, 1, 1, 0, 0))
    assert window.peak_day?(zone.local(2027, 3, 1, 23, 59))
    refute window.peak_day?(zone.local(2027, 1, 2, 0, 0))
    refute window.peak_day?(zone.local(2026, 12, 31, 23, 59))
  end

  test "peak_day? raises ArgumentError unless given a Time or TimeWithZone" do
    window = batch_window

    assert_raises(ArgumentError) { window.peak_day?(nil) }
    assert_raises(ArgumentError) { window.peak_day?("2027-06-01") }
    assert_raises(ArgumentError) { window.peak_day?(Date.new(2027, 6, 1)) }
    assert_raises(ArgumentError) { window.peak_day?(5) }
  end

  # -- monthly_reverification_at --------------------------------------------

  test "monthly_reverification_at never lands on local day 1 including January and December" do
    window = batch_window
    months = [ Date.new(2027, 1, 15), Date.new(2027, 12, 3) ]

    SYNTHETIC_PAYER_IDS.product(months) do |payer_id, month|
      at = window.monthly_reverification_at(month: month, payer_id: payer_id)

      refute_equal 1, at.to_date.day, "expected not day 1 for #{payer_id} #{month}"
    end
  end

  test "monthly_reverification_at never lands on day 1 across 2027 months zones and valid window configs" do
    NEVER_DAY_ONE_ZONES.product(MONTHS_2027).each do |zone_name, month|
      [ {}, *MAXIMAL_VALID_WINDOW_CONFIGS ].each do |config|
        window = Corvid::EligibilityBatchWindow.new(time_zone: zone_name, **config)

        SYNTHETIC_PAYER_IDS_200.each do |payer_id|
          at = window.monthly_reverification_at(month: month, payer_id: payer_id)

          refute_equal 1, at.day, "day 1 for #{zone_name} #{month} #{payer_id} #{config.inspect}"
        end
      end
    end
  end

  test "monthly_reverification_at stays within default window on day 2 18:00 through before day 4 00:00" do
    window = batch_window
    zone = denver_zone
    month = Date.new(2027, 5, 10)
    window_start = zone.local(2027, 5, 2, 18, 0)
    window_end = zone.local(2027, 5, 4, 0, 0)

    SYNTHETIC_PAYER_IDS.each do |payer_id|
      at = window.monthly_reverification_at(month: month, payer_id: payer_id)

      assert_operator at, :>=, window_start
      assert_operator at, :<, window_end
    end
  end

  test "monthly_reverification_at stays within local wall-clock window for Sydney October 2027 DST spring-forward" do
    window = batch_window(time_zone: SYDNEY)
    zone = ActiveSupport::TimeZone[SYDNEY]
    month = Date.new(2027, 10, 1)

    SYNTHETIC_PAYER_IDS_2000.each do |payer_id|
      at = window.monthly_reverification_at(month: month, payer_id: payer_id)

      assert_monthly_window_bounds(zone, month, at, start_hour: 18, span_hours: 30)
      assert_on_slot_boundary(at, slot_minutes: 30)
    end
  end

  test "monthly_reverification_at stays within local wall-clock window for Denver November 2031 DST fall-back" do
    window = batch_window(
      time_zone: DENVER,
      monthly_window_start_hour: 0,
      monthly_window_hours: 48
    )
    zone = ActiveSupport::TimeZone[DENVER]
    month = Date.new(2031, 11, 1)
    window_start = zone.local(2031, 11, 2, 0, 0)
    window_end = zone.local(2031, 11, 4, 0, 0)

    SYNTHETIC_PAYER_IDS_2000.each do |payer_id|
      at = window.monthly_reverification_at(month: month, payer_id: payer_id)

      refute_equal 1, at.day
      assert_operator at, :>=, window_start
      assert_operator at, :<, window_end
    end
  end

  test "monthly_reverification_at for February 2027 Denver stays in February not March" do
    window = batch_window(time_zone: DENVER)
    zone = ActiveSupport::TimeZone[DENVER]
    month = Date.new(2027, 2, 1)

    SYNTHETIC_PAYER_IDS_2000.each do |payer_id|
      at = window.monthly_reverification_at(month: month, payer_id: payer_id)

      assert_equal 2, at.month
      assert_operator at, :>=, zone.local(2027, 2, 2, 18, 0)
      assert_operator at, :<, zone.local(2027, 2, 4, 0, 0)
    end
  end

  test "monthly_reverification_at is deterministic for payer and month" do
    window_a = batch_window
    window_b = batch_window
    month = Date.new(2027, 8, 1)
    payer_id = "PAYER-SYN-007"

    first = window_a.monthly_reverification_at(month: month, payer_id: payer_id)
    second = window_a.monthly_reverification_at(month: Date.new(2027, 8, 20), payer_id: payer_id)
    third = window_b.monthly_reverification_at(month: month, payer_id: payer_id)

    assert_equal first, second
    assert_equal first, third
  end

  test "monthly_reverification_at staggers at least two distinct times across synthetic payers" do
    window = batch_window
    month = Date.new(2027, 6, 15)
    times = SYNTHETIC_PAYER_IDS.map { |id| window.monthly_reverification_at(month: month, payer_id: id) }

    assert_operator times.uniq.size, :>=, 2
  end

  test "monthly_reverification_at staggers at least thirty distinct times across two hundred payers" do
    window = batch_window
    month = Date.new(2027, 6, 1)
    times = SYNTHETIC_PAYER_IDS_200.map { |id| window.monthly_reverification_at(month: month, payer_id: id) }

    assert_operator times.uniq.size, :>=, 30
  end

  test "monthly_reverification_at aligns minutes to slot_minutes" do
    window = batch_window(slot_minutes: 30)
    month = Date.new(2027, 4, 1)

    SYNTHETIC_PAYER_IDS.each do |payer_id|
      at = window.monthly_reverification_at(month: month, payer_id: payer_id)

      assert_equal 0, at.min % 30
      assert_equal 0, at.sec
    end
  end

  test "monthly_reverification_at respects injected monthly window configuration" do
    window = batch_window(monthly_window_start_hour: 20, monthly_window_hours: 4, slot_minutes: 30)
    zone = denver_zone
    month = Date.new(2027, 7, 12)
    window_start = zone.local(2027, 7, 2, 20, 0)
    window_end = zone.local(2027, 7, 3, 0, 0)

    SYNTHETIC_PAYER_IDS.each do |payer_id|
      at = window.monthly_reverification_at(month: month, payer_id: payer_id)

      assert_operator at, :>=, window_start
      assert_operator at, :<, window_end
    end
  end

  test "monthly_reverification_at keeps Denver local times inside window across DST boundary months" do
    window = batch_window(time_zone: DENVER)
    zone = ActiveSupport::TimeZone[DENVER]
    [ Date.new(2027, 3, 1), Date.new(2027, 11, 1) ].each do |month|
      window_start = zone.local(month.year, month.month, 2, 18, 0)
      window_end = zone.local(month.year, month.month, 4, 0, 0)

      SYNTHETIC_PAYER_IDS.each do |payer_id|
        at = window.monthly_reverification_at(month: month, payer_id: payer_id)

        assert_operator at, :>=, window_start
        assert_operator at, :<, window_end
      end
    end
  end

  test "monthly_reverification_at raises ArgumentError for blank payer_id" do
    window = batch_window

    assert_raises(ArgumentError) { window.monthly_reverification_at(month: Date.new(2027, 2, 1), payer_id: nil) }
    assert_raises(ArgumentError) { window.monthly_reverification_at(month: Date.new(2027, 2, 1), payer_id: "") }
    assert_raises(ArgumentError) { window.monthly_reverification_at(month: Date.new(2027, 2, 1), payer_id: "  ") }
  end

  test "monthly_reverification_at raises ArgumentError when payer_id is not a String" do
    window = batch_window
    month = Date.new(2027, 2, 1)

    NON_STRING_PAYER_IDS.each do |bad_id|
      assert_raises(ArgumentError) { window.monthly_reverification_at(month: month, payer_id: bad_id) }
    end
  end

  test "monthly_reverification_at raises ArgumentError when month is not a Date" do
    window = batch_window

    assert_raises(ArgumentError) do
      window.monthly_reverification_at(month: "2027-02-01", payer_id: "PAYER-SYN-001")
    end
    assert_raises(ArgumentError) do
      window.monthly_reverification_at(month: Time.utc(2027, 2, 1), payer_id: "PAYER-SYN-001")
    end
    assert_raises(ArgumentError) do
      window.monthly_reverification_at(month: DateTime.new(2027, 2, 1), payer_id: "PAYER-SYN-001")
    end
  end

  # -- submission_at ----------------------------------------------------------

  test "submission_at defers local month-start peak to day 2 between 00:00 and 06:00" do
    window = batch_window(time_zone: DENVER)
    zone = ActiveSupport::TimeZone[DENVER]
    payer_id = "PAYER-SYN-001"
    day_two_start = zone.local(2027, 9, 2, 0, 0)
    day_two_end = zone.local(2027, 9, 2, 6, 0)

    [ zone.local(2027, 9, 1, 0, 0), zone.local(2027, 9, 1, 23, 59) ].each do |requested|
      at = window.submission_at(requested_at: requested, payer_id: payer_id)

      assert_equal 2, at.to_date.day
      assert_operator at, :>=, day_two_start
      assert_operator at, :<, day_two_end
    end
  end

  test "submission_at with short off_peak_stagger_hours keeps deferred runs before day 2 02:00" do
    window = batch_window(off_peak_stagger_hours: 2)
    zone = denver_zone
    requested = zone.local(2027, 4, 1, 12, 0)
    day_two_start = zone.local(2027, 4, 2, 0, 0)
    day_two_end = zone.local(2027, 4, 2, 2, 0)

    SYNTHETIC_PAYER_IDS_200.each do |payer_id|
      at = window.submission_at(requested_at: requested, payer_id: payer_id)

      assert_equal 2, at.day
      assert_operator at, :>=, day_two_start
      assert_operator at, :<, day_two_end
    end
  end

  test "submission_at never defers onto a later month for Denver February peak requests" do
    assert_raises(ArgumentError) { batch_window(time_zone: DENVER, off_peak_stagger_hours: 720) }

    window = batch_window(time_zone: DENVER, off_peak_stagger_hours: 24)
    zone = ActiveSupport::TimeZone[DENVER]
    requested = zone.local(2027, 2, 1, 12, 0)

    SYNTHETIC_PAYER_IDS_200.each do |payer_id|
      at = window.submission_at(requested_at: requested, payer_id: payer_id)

      assert_equal 2, at.month, "expected February for #{payer_id}"
      assert_operator at, :<, zone.local(2027, 3, 1, 0, 0)
    end
  end

  test "submission_at never lands on day 1 across 2027 months zones and valid window configs" do
    NEVER_DAY_ONE_ZONES.product(MONTHS_2027).each do |zone_name, month|
      [ {}, *MAXIMAL_VALID_WINDOW_CONFIGS ].each do |config|
        window = Corvid::EligibilityBatchWindow.new(time_zone: zone_name, **config)
        zone = ActiveSupport::TimeZone[zone_name]
        requested = zone.local(month.year, month.month, 1, 12, 0)

        SYNTHETIC_PAYER_IDS_200.each do |payer_id|
          at = window.submission_at(requested_at: requested, payer_id: payer_id)

          refute_equal 1, at.day, "day 1 for #{zone_name} #{month} #{payer_id} #{config.inspect}"
        end
      end
    end
  end

  test "submission_at Sydney October 2033 peak stays within day 2 off-peak stagger across DST spring-forward" do
    window = batch_window(time_zone: SYDNEY)
    zone = ActiveSupport::TimeZone[SYDNEY]
    requested = zone.local(2033, 10, 1, 12, 0)
    day_two_start = zone.local(2033, 10, 2, 0, 0)
    day_two_end = zone.local(2033, 10, 2, 6, 0)

    SYNTHETIC_PAYER_IDS_2000.each do |payer_id|
      at = window.submission_at(requested_at: requested, payer_id: payer_id)

      assert_operator at, :>=, day_two_start
      assert_operator at, :<, day_two_end
      assert_on_slot_boundary(at, slot_minutes: 30)
    end
  end

  test "submission_at leaves off-peak requests unchanged" do
    window = batch_window(time_zone: DENVER)
    zone = ActiveSupport::TimeZone[DENVER]
    payer_id = "PAYER-SYN-002"

    last_day_prev_month = zone.local(2027, 10, 31, 23, 30)
    on_second = zone.local(2027, 11, 2, 8, 15)
    mid_month = zone.local(2027, 11, 15, 12, 0)

    assert_equal last_day_prev_month, window.submission_at(requested_at: last_day_prev_month, payer_id: payer_id)
    assert_equal on_second, window.submission_at(requested_at: on_second, payer_id: payer_id)
    assert_equal mid_month, window.submission_at(requested_at: mid_month, payer_id: payer_id)
  end

  test "submission_at uses Denver local date not UTC for peak detection" do
    window = batch_window(time_zone: DENVER)
    zone = ActiveSupport::TimeZone[DENVER]
    payer_id = "PAYER-SYN-003"

    # UTC calendar is the 1st while Denver is still the prior local day — not deferred.
    utc_first_denver_prior = Time.utc(2027, 6, 1, 5, 0, 0).in_time_zone(DENVER)
    assert_equal 31, utc_first_denver_prior.to_date.day

    unchanged = window.submission_at(requested_at: utc_first_denver_prior, payer_id: payer_id)
    assert_equal utc_first_denver_prior, unchanged

    # Denver local month-start peak defers even when UTC calendar is already day 2.
    denver_first_utc_second = zone.local(2027, 6, 1, 22, 0)
    assert_equal 2, denver_first_utc_second.utc.to_date.day

    deferred = window.submission_at(requested_at: denver_first_utc_second, payer_id: payer_id)

    assert_equal 2, deferred.to_date.day
    assert_operator deferred, :>=, zone.local(2027, 6, 2, 0, 0)
    assert_operator deferred, :<, zone.local(2027, 6, 2, 6, 0)
  end

  test "submission_at raises ArgumentError when requested_at is a Date or a String" do
    window = batch_window

    assert_raises(ArgumentError) do
      window.submission_at(requested_at: Date.new(2027, 6, 1), payer_id: "PAYER-SYN-006")
    end
    assert_raises(ArgumentError) do
      window.submission_at(requested_at: "2027-06-01T12:00:00", payer_id: "PAYER-SYN-006")
    end
  end

  test "submission_at returns a value in the configured zone" do
    window = batch_window(time_zone: DENVER)
    payer_id = "PAYER-SYN-007"
    requested = Time.utc(2027, 6, 10, 12, 0)

    result = window.submission_at(requested_at: requested, payer_id: payer_id)

    assert_equal requested, result
    assert_equal DENVER, result.time_zone.name
  end

  test "submission_at is deterministic per payer on month-start peak" do
    window = batch_window(time_zone: DENVER)
    zone = ActiveSupport::TimeZone[DENVER]
    requested = zone.local(2027, 2, 1, 12, 0)

    first = window.submission_at(requested_at: requested, payer_id: "PAYER-SYN-004")
    second = window.submission_at(requested_at: requested, payer_id: "PAYER-SYN-004")

    assert_equal first, second
  end

  test "submission_at raises ArgumentError for nil requested_at or blank payer_id" do
    window = batch_window
    zone = ActiveSupport::TimeZone[DENVER]
    requested = zone.local(2027, 3, 5, 9, 0)

    assert_raises(ArgumentError) { window.submission_at(requested_at: nil, payer_id: "PAYER-SYN-005") }
    assert_raises(ArgumentError) { window.submission_at(requested_at: requested, payer_id: "") }
    assert_raises(ArgumentError) { window.submission_at(requested_at: requested, payer_id: nil) }
  end

  test "submission_at raises ArgumentError when payer_id is not a String" do
    window = batch_window
    zone = denver_zone
    requested = zone.local(2027, 2, 1, 12, 0)

    NON_STRING_PAYER_IDS.each do |bad_id|
      assert_raises(ArgumentError) { window.submission_at(requested_at: requested, payer_id: bad_id) }
    end
  end

  private

  def batch_window(**kwargs)
    Corvid::EligibilityBatchWindow.new(time_zone: DENVER, **kwargs)
  end

  def denver_zone
    ActiveSupport::TimeZone[DENVER]
  end

  def assert_monthly_window_bounds(zone, month, at, start_hour:, span_hours:)
    window_start = zone.local(month.year, month.month, 2, start_hour, 0)
    end_hours = start_hour + span_hours
    window_end = zone.local(month.year, month.month, 2 + end_hours / 24, end_hours % 24, 0)

    assert_operator at, :>=, window_start
    assert_operator at, :<, window_end
  end

  def assert_on_slot_boundary(at, slot_minutes:)
    assert_equal 0, at.min % slot_minutes
    assert_equal 0, at.sec
  end
end
