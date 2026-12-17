# frozen_string_literal: true

module Corvid
  # Optional effective_date / end_date columns (ISO YYYY-MM-DD) in a
  # canonical OPPS or ASC conversion-factor CSV (#352). Shared by
  # CmsOppsParser and CmsAscParser, which pass their own
  # MalformedFileError class.
  #
  # Returns both keys on every row: nil when the column is absent or the
  # cell is blank. A malformed date, a date outside calendar_year, or an
  # end_date before effective_date raises error_class.
  module ConversionFactorPeriodColumns
    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/

    module_function

    def parse(row, calendar_year:, error_class:)
      effective_date = parse_date(row, "effective_date", calendar_year, error_class)
      end_date = parse_date(row, "end_date", calendar_year, error_class)
      if effective_date && end_date && end_date < effective_date
        raise error_class,
              "end_date #{end_date} is before effective_date #{effective_date} in row #{row.to_h.inspect}"
      end
      { effective_date: effective_date, end_date: end_date }
    end

    def parse_date(row, column, calendar_year, error_class)
      raw = row[column].to_s.strip
      return nil if raw.empty?

      date = raw.match?(ISO_DATE) ? Date.iso8601(raw) : nil
      raise error_class, "could not parse #{column}=#{raw.inspect} as YYYY-MM-DD in row #{row.to_h.inspect}" unless date
      unless date.year == calendar_year.to_i
        raise error_class, "#{column}=#{raw} is outside calendar year #{calendar_year} in row #{row.to_h.inspect}"
      end

      date
    rescue Date::Error
      raise error_class, "could not parse #{column}=#{raw.inspect} as YYYY-MM-DD in row #{row.to_h.inspect}"
    end
  end
end
