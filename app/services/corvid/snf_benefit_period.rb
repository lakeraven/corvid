# frozen_string_literal: true

module Corvid
  # Reports whether a hospital stay qualifies a Medicare Part A SNF stay and
  # where a SNF day falls in the 100-day benefit.
  #
  # 42 CFR 409.30(a)(1) (3 consecutive inpatient days, discharge day not
  # counted). 42 CFR 409.30(b)(1) (SNF admission within 30 days; the
  # 409.30(b)(2) exception is not evaluated, so later admissions are
  # undetermined). 42 CFR 409.61(b) (100 SNF days per benefit period, days
  # 1-20 / 21-100).
  #
  # The service does not decide coverage on its own and computes no amounts.
  # Missing or inconsistent dates are undetermined, with a reason. Unknown
  # prior SNF days are never treated as zero.
  class SnfBenefitPeriod
    QUALIFYING_INPATIENT_DAYS = 3
    SNF_ADMISSION_WINDOW_DAYS = 30
    DAYS_1_TO_20_LIMIT = 20
    BENEFIT_PERIOD_DAYS = 100

    class << self
      def qualifying_stay(hospital_admission_date:, hospital_discharge_date:, snf_admission_date:)
        hospital_admission_date = optional_date(hospital_admission_date, "hospital_admission_date")
        hospital_discharge_date = optional_date(hospital_discharge_date, "hospital_discharge_date")
        snf_admission_date = optional_date(snf_admission_date, "snf_admission_date")
        reasons = missing_qualifying_reasons(
          hospital_admission_date:,
          hospital_discharge_date:,
          snf_admission_date:
        )
        return undetermined_stay(reasons) if reasons.any?

        evaluate_qualifying_stay(hospital_admission_date, hospital_discharge_date, snf_admission_date)
      end

      def benefit_day(prior_snf_days_used:, snf_admission_date:, date_of_service:)
        prior_snf_days_used = require_prior_snf_days_used(prior_snf_days_used)
        snf_admission_date = optional_date(snf_admission_date, "snf_admission_date")
        date_of_service = optional_date(date_of_service, "date_of_service")
        reasons = missing_benefit_reasons(
          prior_snf_days_used:,
          snf_admission_date:,
          date_of_service:
        )
        return undetermined_day(reasons) if reasons.any?

        evaluate_benefit_day(prior_snf_days_used, snf_admission_date, date_of_service)
      end

      private

      def evaluate_qualifying_stay(admission, discharge, snf_admission)
        return hospital_discharge_before_admission if discharge < admission

        # Discharge day is not an inpatient day (42 CFR 409.30(a)(1)).
        inpatient_days = whole_days(discharge, admission)
        return snf_admission_before_discharge(inpatient_days) if snf_admission < discharge

        classify_qualifying_stay(inpatient_days, whole_days(snf_admission, discharge))
      end

      # A stay under 3 days is not qualified even when the SNF admission is
      # also outside the 30-day window. Day 30 is inside that window; a later
      # admission is undetermined because 409.30(b)(2) is not evaluated.
      def classify_qualifying_stay(inpatient_days, days_since_discharge)
        if inpatient_days < QUALIFYING_INPATIENT_DAYS
          return under_three_inpatient_days(inpatient_days, days_since_discharge)
        end
        if days_since_discharge > SNF_ADMISSION_WINDOW_DAYS
          return admission_after_window(inpatient_days, days_since_discharge)
        end

        qualified_stay(inpatient_days, days_since_discharge)
      end

      def evaluate_benefit_day(prior_snf_days_used, admission, date_of_service)
        return date_of_service_before_admission if date_of_service < admission

        # The admission day is benefit day 1, plus days already used.
        elapsed = whole_days(date_of_service, admission)
        determined_benefit_day(prior_snf_days_used + elapsed + 1)
      end

      # Day 20 is still days 1-20. Day 100 is still days 21-100. The next day
      # is benefit_exhausted (42 CFR 409.61(b)).
      def phase_for(day_number)
        return "days_1_to_20" if day_number <= DAYS_1_TO_20_LIMIT
        return "days_21_to_100" if day_number <= BENEFIT_PERIOD_DAYS

        "benefit_exhausted"
      end

      def missing_qualifying_reasons(hospital_admission_date:, hospital_discharge_date:, snf_admission_date:)
        reasons = []
        reasons << "hospital_admission_date_missing" if hospital_admission_date.nil?
        reasons << "hospital_discharge_date_missing" if hospital_discharge_date.nil?
        reasons << "snf_admission_date_missing" if snf_admission_date.nil?
        reasons
      end

      def missing_benefit_reasons(prior_snf_days_used:, snf_admission_date:, date_of_service:)
        reasons = []
        reasons << "prior_snf_days_used_unknown" if prior_snf_days_used.nil?
        reasons << "snf_admission_date_missing" if snf_admission_date.nil?
        reasons << "date_of_service_missing" if date_of_service.nil?
        reasons
      end

      def hospital_discharge_before_admission
        undetermined_stay([ "hospital_discharge_before_admission" ])
      end

      def snf_admission_before_discharge(inpatient_days)
        qualifying_stay_result(
          status: "undetermined",
          inpatient_days:,
          days_since_discharge: nil,
          reasons: [ "snf_admission_before_hospital_discharge" ]
        )
      end

      def under_three_inpatient_days(inpatient_days, days_since_discharge)
        qualifying_stay_result(
          status: "not_qualified",
          inpatient_days:,
          days_since_discharge:,
          reasons: [ "qualifying_stay_under_three_days" ]
        )
      end

      def admission_after_window(inpatient_days, days_since_discharge)
        qualifying_stay_result(
          status: "undetermined",
          inpatient_days:,
          days_since_discharge:,
          reasons: [ "snf_admission_after_30_day_window" ]
        )
      end

      def qualified_stay(inpatient_days, days_since_discharge)
        qualifying_stay_result(
          status: "qualified",
          inpatient_days:,
          days_since_discharge:,
          reasons: []
        )
      end

      def undetermined_stay(reasons)
        qualifying_stay_result(
          status: "undetermined",
          inpatient_days: nil,
          days_since_discharge: nil,
          reasons:
        )
      end

      def qualifying_stay_result(status:, inpatient_days:, days_since_discharge:, reasons:)
        SnfQualifyingStay.new(status:, inpatient_days:, days_since_discharge:, reasons:)
      end

      def date_of_service_before_admission
        undetermined_day([ "date_of_service_before_snf_admission" ])
      end

      def determined_benefit_day(day_number)
        benefit_day_result(
          status: "determined",
          day_number:,
          phase: phase_for(day_number),
          reasons: []
        )
      end

      def undetermined_day(reasons)
        benefit_day_result(status: "undetermined", day_number: nil, phase: nil, reasons:)
      end

      def benefit_day_result(status:, day_number:, phase:, reasons:)
        SnfBenefitDay.new(status:, day_number:, phase:, reasons:)
      end

      # Date#- returns a Rational. Two Dates differ by a whole number of days,
      # so convert with to_i only after confirming that.
      def whole_days(later, earlier)
        difference = later - earlier
        unless whole_day_difference?(difference)
          raise ArgumentError, "date difference must be a whole number of days"
        end

        difference.to_i
      end

      def whole_day_difference?(difference)
        difference.is_a?(Rational) && difference.denominator == 1
      end

      # nil is unknown, never zero. true and false are not Integers.
      def require_prior_snf_days_used(value)
        return value if value.nil? || non_negative_integer?(value)

        raise ArgumentError, "prior_snf_days_used must be an Integer greater than or equal to 0"
      end

      def non_negative_integer?(value)
        value.is_a?(Integer) && value >= 0
      end

      # DateTime is a Date subclass, so only an exact Date is accepted.
      # A nil date is missing and is reported by the caller.
      def optional_date(value, label)
        return if value.nil?

        require_date(value, label)
      end

      def require_date(value, label)
        raise ArgumentError, "#{label} must be a Date" unless value.instance_of?(Date)

        # Julian dates are read as their Gregorian calendar day.
        value.gregorian
      end
    end
  end
end
