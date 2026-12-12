# frozen_string_literal: true

require "test_helper"

class Corvid::SnfBenefitPeriodTest < ActiveSupport::TestCase
  # -- qualifying_stay: qualified (42 CFR 409.30(a)(1), 409.30(b)(1)) ----------

  test "qualifying_stay is qualified when inpatient stay is three calendar days per 409.30(a)(1)" do
    # inpatient_days = discharge - admission; discharge day not counted; 2027-01-01..2027-01-03 = 3 days
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 1, 1),
      hospital_discharge_date: Date.new(2027, 1, 4),
      snf_admission_date: Date.new(2027, 1, 4)
    )

    assert_qualifying_stay(
      result,
      status: "qualified",
      inpatient_days: 3,
      days_since_discharge: 0,
      reasons: []
    )
  end

  test "qualifying_stay is qualified when SNF admission is 30 days after hospital discharge" do
    # 42 CFR 409.30(b)(1): days 0..30 inclusive
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 1, 1),
      hospital_discharge_date: Date.new(2027, 1, 4),
      snf_admission_date: Date.new(2027, 2, 3)
    )

    assert_qualifying_stay(
      result,
      status: "qualified",
      inpatient_days: 3,
      days_since_discharge: 30,
      reasons: []
    )
  end

  test "qualifying_stay is qualified when hospital stay crosses year boundary with three inpatient days" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2026, 12, 30),
      hospital_discharge_date: Date.new(2027, 1, 2),
      snf_admission_date: Date.new(2027, 1, 2)
    )

    assert_qualifying_stay(
      result,
      status: "qualified",
      inpatient_days: 3,
      days_since_discharge: 0,
      reasons: []
    )
  end

  # -- qualifying_stay: not_qualified ------------------------------------------

  test "qualifying_stay is not_qualified when inpatient stay is two calendar days" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 1, 1),
      hospital_discharge_date: Date.new(2027, 1, 3),
      snf_admission_date: Date.new(2027, 1, 3)
    )

    assert_qualifying_stay(
      result,
      status: "not_qualified",
      inpatient_days: 2,
      days_since_discharge: 0,
      reasons: [ "qualifying_stay_under_three_days" ]
    )
  end

  test "qualifying_stay is not_qualified when admission and discharge are the same calendar day" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 6, 10),
      hospital_discharge_date: Date.new(2027, 6, 10),
      snf_admission_date: Date.new(2027, 6, 10)
    )

    assert_qualifying_stay(
      result,
      status: "not_qualified",
      inpatient_days: 0,
      days_since_discharge: 0,
      reasons: [ "qualifying_stay_under_three_days" ]
    )
  end

  test "qualifying_stay is not_qualified for under three day stay even when SNF admission is beyond 30 day window" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 1, 1),
      hospital_discharge_date: Date.new(2027, 1, 3),
      snf_admission_date: Date.new(2027, 2, 17)
    )

    assert_qualifying_stay(
      result,
      status: "not_qualified",
      inpatient_days: 2,
      days_since_discharge: 45,
      reasons: [ "qualifying_stay_under_three_days" ]
    )
  end

  # -- qualifying_stay: undetermined -------------------------------------------

  test "qualifying_stay is undetermined when SNF admission is 31 days after hospital discharge" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 1, 1),
      hospital_discharge_date: Date.new(2027, 1, 4),
      snf_admission_date: Date.new(2027, 2, 4)
    )

    assert_qualifying_stay(
      result,
      status: "undetermined",
      inpatient_days: 3,
      days_since_discharge: 31,
      reasons: [ "snf_admission_after_30_day_window" ]
    )
  end

  test "qualifying_stay is undetermined when hospital discharge is before hospital admission" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 3, 10),
      hospital_discharge_date: Date.new(2027, 3, 9),
      snf_admission_date: Date.new(2027, 3, 15)
    )

    assert_qualifying_stay(
      result,
      status: "undetermined",
      inpatient_days: nil,
      days_since_discharge: nil,
      reasons: [ "hospital_discharge_before_admission" ]
    )
  end

  test "qualifying_stay is undetermined when SNF admission is before hospital discharge" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 4, 1),
      hospital_discharge_date: Date.new(2027, 4, 5),
      snf_admission_date: Date.new(2027, 4, 4)
    )

    assert_qualifying_stay(
      result,
      status: "undetermined",
      inpatient_days: 4,
      days_since_discharge: nil,
      reasons: [ "snf_admission_before_hospital_discharge" ]
    )
  end

  test "qualifying_stay is undetermined when hospital admission date is missing" do
    result = qualifying_stay(
      hospital_admission_date: nil,
      hospital_discharge_date: Date.new(2027, 1, 4),
      snf_admission_date: Date.new(2027, 1, 4)
    )

    assert_qualifying_stay(
      result,
      status: "undetermined",
      inpatient_days: nil,
      days_since_discharge: nil,
      reasons: [ "hospital_admission_date_missing" ]
    )
  end

  test "qualifying_stay is undetermined when hospital discharge date is missing" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 1, 1),
      hospital_discharge_date: nil,
      snf_admission_date: Date.new(2027, 1, 4)
    )

    assert_qualifying_stay(
      result,
      status: "undetermined",
      inpatient_days: nil,
      days_since_discharge: nil,
      reasons: [ "hospital_discharge_date_missing" ]
    )
  end

  test "qualifying_stay is undetermined when SNF admission date is missing" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 1, 1),
      hospital_discharge_date: Date.new(2027, 1, 4),
      snf_admission_date: nil
    )

    assert_qualifying_stay(
      result,
      status: "undetermined",
      inpatient_days: nil,
      days_since_discharge: nil,
      reasons: [ "snf_admission_date_missing" ]
    )
  end

  test "qualifying_stay lists all missing dates in argument order when every date is missing" do
    result = qualifying_stay(
      hospital_admission_date: nil,
      hospital_discharge_date: nil,
      snf_admission_date: nil
    )

    assert_qualifying_stay(
      result,
      status: "undetermined",
      inpatient_days: nil,
      days_since_discharge: nil,
      reasons: [
        "hospital_admission_date_missing",
        "hospital_discharge_date_missing",
        "snf_admission_date_missing"
      ]
    )
  end

  # -- qualifying_stay: immutability -------------------------------------------

  test "qualifying_stay returns frozen SnfQualifyingStay and frozen reasons" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 1, 1),
      hospital_discharge_date: Date.new(2027, 1, 4),
      snf_admission_date: Date.new(2027, 1, 4)
    )

    assert_instance_of Corvid::SnfQualifyingStay, result
    assert result.frozen?
    assert result.reasons.frozen?
    result.reasons.each { |reason| assert reason.frozen? }
    assert_raises(FrozenError) { result.reasons << "mutated" }
  end

  test "qualifying_stay returns Integer inpatient_days and days_since_discharge when computed" do
    result = qualifying_stay(
      hospital_admission_date: Date.new(2027, 1, 1),
      hospital_discharge_date: Date.new(2027, 1, 4),
      snf_admission_date: Date.new(2027, 1, 10)
    )

    assert_instance_of Integer, result.inpatient_days
    assert_instance_of Integer, result.days_since_discharge
  end

  # -- qualifying_stay: ArgumentError ------------------------------------------

  test "qualifying_stay raises ArgumentError for non-Date hospital admission types" do
    discharge = Date.new(2027, 1, 4)
    snf = Date.new(2027, 1, 4)

    [ "2027-01-01", Time.utc(2027, 1, 1), DateTime.new(2027, 1, 1), 20_270_101 ].each do |bad_date|
      error = assert_raises(ArgumentError) do
        qualifying_stay(
          hospital_admission_date: bad_date,
          hospital_discharge_date: discharge,
          snf_admission_date: snf
        )
      end
      refute_includes error.message, bad_date.to_s
    end
  end

  test "qualifying_stay raises ArgumentError for non-Date hospital discharge types" do
    admission = Date.new(2027, 1, 1)
    snf = Date.new(2027, 1, 4)

    [ "2027-01-04", Time.utc(2027, 1, 4), DateTime.new(2027, 1, 4) ].each do |bad_date|
      assert_raises(ArgumentError) do
        qualifying_stay(
          hospital_admission_date: admission,
          hospital_discharge_date: bad_date,
          snf_admission_date: snf
        )
      end
    end
  end

  test "qualifying_stay raises ArgumentError for non-Date SNF admission types" do
    admission = Date.new(2027, 1, 1)
    discharge = Date.new(2027, 1, 4)

    [ "2027-01-04", Time.utc(2027, 1, 4), DateTime.new(2027, 1, 4) ].each do |bad_date|
      assert_raises(ArgumentError) do
        qualifying_stay(
          hospital_admission_date: admission,
          hospital_discharge_date: discharge,
          snf_admission_date: bad_date
        )
      end
    end
  end

  # -- benefit_day: determined (42 CFR 409.61(b) phases) -----------------------

  test "benefit_day is day one in days_1_to_20 when prior use is zero and date of service is SNF admission" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 1,
      phase: "days_1_to_20",
      reasons: []
    )
  end

  test "benefit_day is day 20 in days_1_to_20 phase" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission + 19
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 20,
      phase: "days_1_to_20",
      reasons: []
    )
  end

  test "benefit_day is day 21 in days_21_to_100 phase" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission + 20
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 21,
      phase: "days_21_to_100",
      reasons: []
    )
  end

  test "benefit_day is day 100 in days_21_to_100 phase" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission + 99
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 100,
      phase: "days_21_to_100",
      reasons: []
    )
  end

  test "benefit_day is benefit_exhausted when day number exceeds 100" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission + 100
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 101,
      phase: "benefit_exhausted",
      reasons: []
    )
  end

  test "benefit_day is benefit_exhausted when prior use plus stay reaches day 101" do
    admission = Date.new(2027, 8, 1)

    result = benefit_day(
      prior_snf_days_used: 95,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission + 5
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 101,
      phase: "benefit_exhausted",
      reasons: []
    )
  end

  test "benefit_day is benefit_exhausted when prior use is already 100 on admission day" do
    admission = Date.new(2027, 9, 15)

    result = benefit_day(
      prior_snf_days_used: 100,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 101,
      phase: "benefit_exhausted",
      reasons: []
    )
  end

  test "benefit_day is day 96 in days_21_to_100 when five non-utilization days fall within the stay" do
    admission = Date.new(2027, 5, 1)
    date_of_service = Date.new(2027, 8, 9)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 5,
      snf_admission_date: admission,
      date_of_service: date_of_service
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 96,
      phase: "days_21_to_100",
      reasons: []
    )
  end

  test "benefit_day is determined day one when non_utilization_days equals elapsed calendar days" do
    admission = Date.new(2027, 5, 1)
    date_of_service = Date.new(2027, 5, 4)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 3,
      snf_admission_date: admission,
      date_of_service: date_of_service
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 1,
      phase: "days_1_to_20",
      reasons: []
    )
  end

  test "benefit_day returns Integer day_number when determined" do
    admission = Date.new(2027, 7, 1)

    result = benefit_day(
      prior_snf_days_used: 10,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission + 3
    )

    assert_instance_of Integer, result.day_number
  end

  # -- benefit_day: undetermined -----------------------------------------------

  test "benefit_day is undetermined when prior SNF days used is unknown" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: nil,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "prior_snf_days_used_unknown" ]
    )
  end

  test "benefit_day is undetermined when SNF admission date is missing" do
    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 0,
      snf_admission_date: nil,
      date_of_service: Date.new(2027, 5, 1)
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "snf_admission_date_missing" ]
    )
  end

  test "benefit_day is undetermined when date of service is missing" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: nil
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "date_of_service_missing" ]
    )
  end

  test "benefit_day lists missing inputs in argument order when all inputs are missing" do
    result = benefit_day(
      prior_snf_days_used: nil,
      non_utilization_days: nil,
      snf_admission_date: nil,
      date_of_service: nil
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [
        "prior_snf_days_used_unknown",
        "non_utilization_days_unknown",
        "snf_admission_date_missing",
        "date_of_service_missing"
      ]
    )
  end

  test "benefit_day is undetermined when non_utilization_days is unknown" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: nil,
      snf_admission_date: admission,
      date_of_service: admission
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "non_utilization_days_unknown" ]
    )
  end

  test "benefit_day is undetermined when prior SNF days used exceeds benefit period" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: 101,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "prior_snf_days_used_exceeds_benefit_period" ]
    )
  end

  test "benefit_day is undetermined when non_utilization_days exceeds elapsed stay" do
    admission = Date.new(2027, 5, 1)
    date_of_service = Date.new(2027, 5, 4)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 4,
      snf_admission_date: admission,
      date_of_service: date_of_service
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "non_utilization_days_exceed_stay" ]
    )
  end

  test "benefit_day is undetermined when date of service is before SNF admission" do
    admission = Date.new(2027, 5, 10)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission - 1
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "date_of_service_before_snf_admission" ]
    )
  end

  test "benefit_day is undetermined when long non-utilization may have ended benefit period" do
    admission = Date.new(2027, 1, 1)

    result = benefit_day(
      prior_snf_days_used: 100,
      non_utilization_days: 400,
      snf_admission_date: admission,
      date_of_service: admission + 400
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "benefit_period_may_have_ended" ]
    )
  end

  test "benefit_day is undetermined when non_utilization_days is 60 per 42 CFR 409.60(b)" do
    admission = Date.new(2027, 1, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 60,
      snf_admission_date: admission,
      date_of_service: admission + 60
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "benefit_period_may_have_ended" ]
    )
  end

  test "benefit_day is determined day one when non_utilization_days is 59" do
    admission = Date.new(2027, 1, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 59,
      snf_admission_date: admission,
      date_of_service: admission + 59
    )

    assert_benefit_day(
      result,
      status: "determined",
      day_number: 1,
      phase: "days_1_to_20",
      reasons: []
    )
  end

  test "benefit_day checks non_utilization_days_exceed_stay before benefit period may have ended" do
    admission = Date.new(2027, 1, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 61,
      snf_admission_date: admission,
      date_of_service: admission + 60
    )

    assert_benefit_day(
      result,
      status: "undetermined",
      day_number: nil,
      phase: nil,
      reasons: [ "non_utilization_days_exceed_stay" ]
    )
  end

  # -- benefit_day: immutability -----------------------------------------------

  test "benefit_day returns frozen SnfBenefitDay and frozen reasons" do
    admission = Date.new(2027, 5, 1)

    result = benefit_day(
      prior_snf_days_used: 0,
      non_utilization_days: 0,
      snf_admission_date: admission,
      date_of_service: admission
    )

    assert_instance_of Corvid::SnfBenefitDay, result
    assert result.frozen?
    assert result.reasons.frozen?
    result.reasons.each { |reason| assert reason.frozen? }
  end

  # -- benefit_day: ArgumentError ------------------------------------------------

  test "benefit_day raises ArgumentError for invalid prior_snf_days_used types" do
    admission = Date.new(2027, 5, 1)

    [ -1, 1.5, "3", true, false ].each do |bad_prior|
      error = assert_raises(ArgumentError) do
        benefit_day(
          prior_snf_days_used: bad_prior,
          non_utilization_days: 0,
          snf_admission_date: admission,
          date_of_service: admission
        )
      end
      refute_includes error.message, bad_prior.to_s
    end
  end

  test "benefit_day raises ArgumentError for invalid non_utilization_days types" do
    admission = Date.new(2027, 5, 1)

    [ -1, 1.5, "2", true, false ].each do |bad_non_util|
      error = assert_raises(ArgumentError) do
        benefit_day(
          prior_snf_days_used: 0,
          non_utilization_days: bad_non_util,
          snf_admission_date: admission,
          date_of_service: admission
        )
      end
      refute_includes error.message, bad_non_util.to_s
    end
  end

  test "benefit_day raises ArgumentError for non-Date snf_admission_date" do
    dos = Date.new(2027, 5, 1)

    [ "2027-05-01", Time.utc(2027, 5, 1), DateTime.new(2027, 5, 1) ].each do |bad_date|
      error = assert_raises(ArgumentError) do
        benefit_day(
          prior_snf_days_used: 0,
          non_utilization_days: 0,
          snf_admission_date: bad_date,
          date_of_service: dos
        )
      end
      assert_includes error.message, "snf_admission_date"
    end
  end

  test "benefit_day raises ArgumentError for non-Date date_of_service" do
    admission = Date.new(2027, 5, 1)

    [ "2027-05-01", Time.utc(2027, 5, 1), DateTime.new(2027, 5, 1) ].each do |bad_date|
      error = assert_raises(ArgumentError) do
        benefit_day(
          prior_snf_days_used: 0,
          non_utilization_days: 0,
          snf_admission_date: admission,
          date_of_service: bad_date
        )
      end
      assert_includes error.message, "date_of_service"
    end
  end

  private

  def qualifying_stay(hospital_admission_date:, hospital_discharge_date:, snf_admission_date:)
    Corvid::SnfBenefitPeriod.qualifying_stay(
      hospital_admission_date:,
      hospital_discharge_date:,
      snf_admission_date:
    )
  end

  def benefit_day(prior_snf_days_used:, non_utilization_days:, snf_admission_date:, date_of_service:)
    Corvid::SnfBenefitPeriod.benefit_day(
      prior_snf_days_used:,
      non_utilization_days:,
      snf_admission_date:,
      date_of_service:
    )
  end

  def assert_qualifying_stay(result, status:, inpatient_days:, days_since_discharge:, reasons:)
    assert_instance_of Corvid::SnfQualifyingStay, result
    assert_equal status, result.status

    if inpatient_days.nil?
      assert_nil result.inpatient_days
    else
      assert_equal inpatient_days, result.inpatient_days
    end

    if days_since_discharge.nil?
      assert_nil result.days_since_discharge
    else
      assert_equal days_since_discharge, result.days_since_discharge
    end

    assert_equal reasons, result.reasons
  end

  def assert_benefit_day(result, status:, day_number:, phase:, reasons:)
    assert_instance_of Corvid::SnfBenefitDay, result
    assert_equal status, result.status

    if day_number.nil?
      assert_nil result.day_number
    else
      assert_equal day_number, result.day_number
    end

    if phase.nil?
      assert_nil result.phase
    else
      assert_equal phase, result.phase
    end

    assert_equal reasons, result.reasons
  end
end
