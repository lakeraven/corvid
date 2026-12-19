# frozen_string_literal: true

module Corvid
  # Effective periods for a CMS conversion factor (#352), shared by
  # OppsConversionFactor and AscConversionFactor.
  #
  # A row covers the dates from effective_date through end_date, both
  # inside calendar_year. A nil effective_date means Jan 1 and a nil
  # end_date means Dec 31, so a row with both nil is a whole-year row.
  #
  # Payment arithmetic: a date of service must resolve to exactly one
  # row. `resolve` never guesses. A date that no row covers (a gap) or
  # that two rows cover (an overlap) is :unresolved, which callers must
  # report as "could not price", never as a fallback to NATIONAL, to the
  # year's other value or to a stub. :not_loaded means there is no row
  # for the year at the locality or NATIONAL at all.
  module ConversionFactorPeriods
    extend ActiveSupport::Concern

    # status is :found (row is the one covering row), :not_loaded or
    # :unresolved (row is nil for both).
    Resolution = Data.define(:status, :row) do
      def found?
        status == :found
      end
    end

    included do
      validate :effective_period_within_calendar_year
    end

    class_methods do
      # Picks the locality first, then the period. The requested
      # locality is used when it has any row for the year; NATIONAL only
      # when it has none. A locality whose rows miss the date does not
      # borrow NATIONAL. One query loads both localities' rows.
      def resolve(calendar_year:, locality:, on:)
        raise ArgumentError, "resolve needs a date (on:)" if on.nil?

        # A Time or TimeWithZone service date is its calendar date.
        on = on.to_date
        national = self::NATIONAL_LOCALITY
        by_locality = where(calendar_year: calendar_year, locality: [ locality, national ].uniq)
                        .to_a.group_by(&:locality)
        candidates = by_locality[locality].presence || by_locality[national]
        return Resolution.new(status: :not_loaded, row: nil) if candidates.blank?

        covering = candidates.select { |row| row.covers?(on) }
        return Resolution.new(status: :found, row: covering.first) if covering.size == 1

        Resolution.new(status: :unresolved, row: nil)
      end
    end

    def period_start
      effective_date || Date.new(calendar_year, 1, 1)
    end

    def period_end
      end_date || Date.new(calendar_year, 12, 31)
    end

    # True when `date` falls inside this row's period. A date outside
    # calendar_year is never covered, even by a whole-year row, and a
    # row whose own bounds leave calendar_year (possible only through a
    # bulk insert that skips validation) is malformed and covers nothing.
    def covers?(date)
      return false if date.nil? || calendar_year.nil?

      date = date.to_date
      return false unless date.year == calendar_year && period_within_calendar_year?

      date.between?(period_start, period_end)
    end

    def period_within_calendar_year?
      [ effective_date, end_date ].compact.all? { |bound| bound.year == calendar_year }
    end

    private

    def effective_period_within_calendar_year
      return if calendar_year.nil?

      { effective_date: effective_date, end_date: end_date }.each do |attr, value|
        next if value.nil? || value.year == calendar_year

        errors.add(attr, "must fall inside calendar year #{calendar_year}")
      end
      return if effective_date.nil? || end_date.nil? || end_date >= effective_date

      errors.add(:end_date, "must not be before effective_date")
    end
  end
end
