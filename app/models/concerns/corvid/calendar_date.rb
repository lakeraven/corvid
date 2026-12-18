# frozen_string_literal: true

module Corvid
  # A Date, or a real ISO-8601 calendar date (YYYY-MM-DD). DateTime is a
  # Date subclass and is refused, as are Time, integers, and any other
  # value. An impossible day such as 30 February is refused rather than
  # rolled forward.
  module CalendarDate
    extend ActiveSupport::Concern

    # The only string form accepted. Other forms, such as 03/04/2026, are
    # ambiguous, and an impossible day such as 30 February must not roll
    # forward into a real date.
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/

    class_methods do
      # A Date, or a real ISO calendar date. Anything else, including
      # DateTime, is nil so callers can refuse it instead of guessing.
      def calendar_date(value)
        return value if value.instance_of?(::Date)
        return iso_calendar_date(value) if value.is_a?(::String)

        nil
      end

      private

      def iso_calendar_date(value)
        match = ISO_DATE.match(value)
        return if match.nil?

        year = match[:year].to_i
        month = match[:month].to_i
        day = match[:day].to_i
        return unless ::Date.valid_date?(year, month, day)

        ::Date.new(year, month, day)
      end
    end
  end
end
