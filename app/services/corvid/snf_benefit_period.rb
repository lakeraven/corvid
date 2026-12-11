# frozen_string_literal: true

module Corvid
  # Reports whether a hospital stay qualifies a Medicare Part A SNF stay and
  # where a utilization day falls in the 100-day benefit.
  #
  # 42 CFR 409.30(a)(1) (3 consecutive inpatient days in one or more
  # hospitals, discharge day not counted). 42 CFR 409.30(b)(1) (SNF
  # admission within 30 days; the 409.30(b)(2) exception is not evaluated,
  # so later admissions are undetermined). 42 CFR 409.61(b) (100 SNF days
  # per benefit period, days 1-20 / 21-100).
  #
  # hospital_admission_date and hospital_discharge_date describe one
  # continuous inpatient stay: the formal inpatient admission date
  # (observation and emergency-department time before the inpatient order
  # do not count) through the final discharge. The caller merges a direct
  # hospital-to-hospital transfer into that one stay, because 409.30(a)(1)
  # counts consecutive days in one or more hospitals. A span containing a
  # non-inpatient gap is not one stay.
  #
  # "qualified" and "not_qualified" describe only the three-day and 30-day
  # date rules. A 3-day-stay waiver (for example under a Medicare Advantage
  # plan or a CMS demonstration) and every other coverage condition are not
  # evaluated.
  #
  # benefit_day reports the ordinal position of a utilization day only. It
  # does not decide that the day is covered. date_of_service must itself be
  # a utilization day. Unknown prior SNF days, and an unknown count of
  # non-utilization days, are never treated as zero.
  #
  # 42 CFR 409.60(b): a benefit period ends after 60 consecutive days
  # without inpatient hospital or skilled care. benefit_day is undetermined
  # ("benefit_period_may_have_ended") when non_utilization_days is
  # BENEFIT_PERIOD_ENDING_GAP_DAYS or more, because the service cannot tell
  # whether those days were consecutive.
  #
  # prior_snf_days_used is the SNF days already used in the current benefit
  # period, as reported by the payer. Apart from the 60-day guard above,
  # the service does not evaluate whether a benefit period has ended or a
  # new one begun. "benefit_exhausted" means past day 100 of that benefit
  # period.
  #
  # The service does not decide coverage on its own and computes no amounts.
  # Missing or inconsistent inputs are undetermined, with a reason.
  class SnfBenefitPeriod
    QUALIFYING_INPATIENT_DAYS = 3
    SNF_ADMISSION_WINDOW_DAYS = 30
    DAYS_1_TO_20_LIMIT = 20
    BENEFIT_PERIOD_DAYS = 100
    # 42 CFR 409.60(b): a benefit period ends after 60 consecutive days
    # without inpatient hospital or skilled care. The service cannot tell
    # whether the non-utilization days were consecutive.
    BENEFIT_PERIOD_ENDING_GAP_DAYS = 60

    class << self
      # One continuous inpatient stay, measured only by the three-day and
      # 30-day date rules. hospital_admission_date and hospital_discharge_date
      # are the formal inpatient admission date (observation and
      # emergency-department time before the inpatient order do not count)
      # through the final discharge. The caller merges a direct
      # hospital-to-hospital transfer into that one stay: 42 CFR 409.30(a)(1)
      # counts consecutive days in one or more hospitals. A span containing a
      # non-inpatient gap is not one stay.
      #
      # "qualified" and "not_qualified" describe only those date rules. A
      # 3-day-stay waiver (for example under a Medicare Advantage plan or a
      # CMS demonstration) and every other coverage condition are not
      # evaluated.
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

      # Ordinal position of a utilization day only. This does not decide that
      # the day is covered. date_of_service must itself be a utilization day,
      # so it is not included in non_utilization_days. That count is the
      # non-utilization days from snf_admission_date through the day before
      # date_of_service. nil is unknown and is undetermined, never zero.
      #
      # 42 CFR 409.60(b): a benefit period ends after 60 consecutive days
      # without inpatient hospital or skilled care. non_utilization_days of
      # BENEFIT_PERIOD_ENDING_GAP_DAYS or more is undetermined
      # ("benefit_period_may_have_ended"), because the service cannot tell
      # whether those days were consecutive.
      #
      # prior_snf_days_used is the SNF days already used in the current
      # benefit period, as reported by the payer. Apart from the 60-day
      # guard above, the service does not evaluate whether a benefit period
      # has ended or a new one begun. "benefit_exhausted" means past day 100
      # of that benefit period.
      def benefit_day(prior_snf_days_used:, non_utilization_days:, snf_admission_date:, date_of_service:)
        prior_snf_days_used = require_non_negative_integer(prior_snf_days_used, "prior_snf_days_used")
        non_utilization_days = require_non_negative_integer(non_utilization_days, "non_utilization_days")
        snf_admission_date = optional_date(snf_admission_date, "snf_admission_date")
        date_of_service = optional_date(date_of_service, "date_of_service")
        reasons = missing_benefit_reasons(
          prior_snf_days_used:,
          non_utilization_days:,
          snf_admission_date:,
          date_of_service:
        )
        return undetermined_day(reasons) if reasons.any?

        evaluate_benefit_day(prior_snf_days_used, non_utilization_days, snf_admission_date, date_of_service)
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

      # day_number = prior + (date of service - admission) - non_utilization_days + 1.
      # Undetermined, in order, with no day number or phase: prior use greater
      # than 100, a date of service before admission, non_utilization_days
      # greater than (date of service - admission), then non_utilization_days
      # of BENEFIT_PERIOD_ENDING_GAP_DAYS or more.
      def evaluate_benefit_day(prior_snf_days_used, non_utilization_days, admission, date_of_service)
        return prior_use_exceeds_benefit_period if prior_snf_days_used > BENEFIT_PERIOD_DAYS
        return date_of_service_before_admission if date_of_service < admission

        elapsed = whole_days(date_of_service, admission)
        return non_utilization_exceeds_stay if non_utilization_days > elapsed
        return benefit_period_may_have_ended if non_utilization_days >= BENEFIT_PERIOD_ENDING_GAP_DAYS

        determined_benefit_day(prior_snf_days_used + elapsed - non_utilization_days + 1)
      end

      # Day 20 is still days 1-20. Day 100 is still days 21-100. The next day
      # is benefit_exhausted: past day 100 of the current benefit period
      # (42 CFR 409.61(b)).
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

      def missing_benefit_reasons(prior_snf_days_used:, non_utilization_days:, snf_admission_date:, date_of_service:)
        reasons = []
        reasons << "prior_snf_days_used_unknown" if prior_snf_days_used.nil?
        reasons << "non_utilization_days_unknown" if non_utilization_days.nil?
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

      def prior_use_exceeds_benefit_period
        undetermined_day([ "prior_snf_days_used_exceeds_benefit_period" ])
      end

      def date_of_service_before_admission
        undetermined_day([ "date_of_service_before_snf_admission" ])
      end

      def non_utilization_exceeds_stay
        undetermined_day([ "non_utilization_days_exceed_stay" ])
      end

      def benefit_period_may_have_ended
        undetermined_day([ "benefit_period_may_have_ended" ])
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
      # The message names the argument and does not include the value.
      def require_non_negative_integer(value, label)
        return value if value.nil? || non_negative_integer?(value)

        raise ArgumentError, "#{label} must be an Integer greater than or equal to 0"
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
