# frozen_string_literal: true

module Corvid
  # One recorded Medicaid renewal or redetermination date for a member.
  # Codes only: where the date came from, the day it was known, and the
  # due date when the source supplied one.
  #
  # A nil renewal_due_on means the date is unknown. It is never a
  # determination that the member is not due, and a missing row is not a
  # row: nothing was recorded.
  #
  # Append-only. A later fact is a new row. The current fact for a member
  # is the row with the latest as_of_on, and the highest id when two rows
  # share that day. The original row is never edited or deleted.
  #
  # Dates fail closed. as_of_on and renewal_due_on accept a Date on the
  # default reform (Date::ITALY) or an ISO-8601 calendar date (YYYY-MM-DD)
  # that Date.valid_civil? accepts. A Julian or proleptic-Gregorian Date
  # is refused, so validations never run on a different day than the one
  # stored. A Date with a fractional day is refused, not truncated to the
  # whole day. A Time, a DateTime, a locale date, an impossible day, or
  # any other value is a validation error rather than stored as a blank
  # or a guess.
  # as_of_on must fall on 2000-01-01 or later and not after today. A
  # renewal_due_on, when present, has the same floor and may not be more
  # than two years after as_of_on. The two-year rule applies to every
  # as_of_on, including the earliest day.
  #
  # facility_identifier may be nil when the member is not assigned to a
  # facility. Otherwise it must be a non-blank String equal to its own
  # strip. A blank, padded, or non-String value is refused, not stored.
  # patient_identifier must be a String equal to its own strip. A number,
  # a symbol, an array, or a padded value is a validation error rather
  # than coerced into an identifier.
  class MedicaidRenewal < Corvid::ApplicationRecord
    self.table_name = "corvid_medicaid_renewals"

    include TenantScoped

    # Same set as corvid_medicaid_renewals_source_check.
    SOURCES = %w[eligibility_response state_case_data staff_entry].freeze

    # The earliest as_of_on or renewal_due_on accepted. An earlier value is
    # a mistyped or mis-parsed date, not a renewal this system records.
    EARLIEST_ON = ::Date.new(2000, 1, 1).freeze

    # The only string form accepted for a date. Other forms, such as
    # 03/04/2026, are ambiguous, and an impossible day such as 30 February
    # must not roll forward into a real date.
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/

    # inspect reads this model's filter. SQL bind logging reads
    # ActiveRecord::Base.filter_attributes, registered at boot by the
    # engine with this same pair, so the values stay out of the log
    # before this class is autoloaded and a reload cannot append them
    # again.
    FILTERED_ATTRIBUTES = %w[patient_identifier renewal_due_on].freeze
    self.filter_attributes |= FILTERED_ATTRIBUTES

    validates :patient_identifier, presence: true
    validates :source, inclusion: { in: SOURCES }
    validates :as_of_on, presence: true
    validate :patient_identifier_is_a_string
    validate :facility_identifier_not_blank
    validate :as_of_on_parseable
    validate :renewal_due_on_parseable
    validate :as_of_on_in_range
    validate :renewal_due_on_in_range

    # The current row for one member, or nil when none has been recorded.
    # Nil is "nothing recorded", not a due date and not "not due".
    # The argument must be a String. Anything else raises ArgumentError
    # with a fixed message that does not include the caller's value.
    def self.current_for(patient_identifier)
      unless patient_identifier.instance_of?(::String)
        raise ArgumentError, "patient_identifier must be a String"
      end

      where(patient_identifier: patient_identifier).order(as_of_on: :desc, id: :desc).first
    end

    # A Date on the default reform (Date::ITALY) with no fractional day,
    # or a real ISO calendar date. A Julian or proleptic-Gregorian Date,
    # a Date with a fractional day, a DateTime, or anything else is nil
    # so callers refuse it instead of guessing.
    def self.calendar_date(value)
      return value if value.instance_of?(::Date) && value.start == ::Date::ITALY && value.day_fraction.zero?
      return iso_calendar_date(value) if value.is_a?(::String)

      nil
    end

    def renewal_date_known?
      renewal_due_on.is_a?(::Date)
    end

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    class << self
      private

      def iso_calendar_date(value)
        match = ISO_DATE.match(value)
        return if match.nil?

        year = match[:year].to_i
        month = match[:month].to_i
        day = match[:day].to_i
        return unless ::Date.valid_civil?(year, month, day)

        ::Date.new(year, month, day)
      end
    end

    private

    # The value the caller passed, before the string column casts a number,
    # a symbol, or an array into text. Nil stays the presence error. A
    # String must equal its own strip; padding is an error.
    def patient_identifier_is_a_string
      raw = patient_identifier_before_type_cast
      return if raw.nil?
      return if raw.instance_of?(::String) && raw == raw.strip

      errors.add(:patient_identifier, "must be a String")
    end

    # Nil means unassigned. Anything else must be a non-blank String equal
    # to its own strip, read before the string column casts other types.
    def facility_identifier_not_blank
      raw = facility_identifier_before_type_cast
      return if raw.nil?
      return if raw.instance_of?(::String) && !raw.strip.empty? && raw == raw.strip

      errors.add(:facility_identifier, "can't be blank")
    end

    def as_of_on_parseable
      return if as_of_on_before_type_cast.nil? || accepted_on(:as_of_on)

      errors.add(:as_of_on, "is not a valid date")
    end

    def renewal_due_on_parseable
      return if renewal_due_on_before_type_cast.nil? || accepted_on(:renewal_due_on)

      errors.add(:renewal_due_on, "is not a valid date")
    end

    def as_of_on_in_range
      date = accepted_on(:as_of_on)
      return if date.nil?

      errors.add(:as_of_on, "cannot be in the future") if date > ::Date.current
      errors.add(:as_of_on, "is before 2000-01-01") if date < EARLIEST_ON
    end

    def renewal_due_on_in_range
      due = accepted_on(:renewal_due_on)
      return if due.nil?

      errors.add(:renewal_due_on, "is before 2000-01-01") if due < EARLIEST_ON
      as_of = accepted_on(:as_of_on)
      return if as_of.nil? || due <= as_of + 2.years

      errors.add(:renewal_due_on, "is more than two years after as_of_on")
    end

    # The raw value, when it is a calendar date the column will store as
    # that same day. A cast that disagrees with the raw value is refused.
    def accepted_on(attribute)
      parsed = self.class.calendar_date(public_send(:"#{attribute}_before_type_cast"))
      return if parsed.nil?

      parsed if public_send(attribute) == parsed
    end
  end
end
