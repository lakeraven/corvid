# frozen_string_literal: true

require "csv"

module Corvid
  # Optional effective_date / end_date columns (ISO YYYY-MM-DD) in a
  # canonical OPPS or ASC conversion-factor CSV (#352). Shared by
  # CmsOppsParser and CmsAscParser, which pass their own
  # MalformedFileError class.
  #
  # Returns both keys on every row: nil when the column is absent or the
  # cell is blank. A malformed date, a date outside calendar_year, or an
  # end_date before effective_date raises error_class.
  #
  # `rows` reads the whole conversion-factor file strictly: every header
  # (after stripping surrounding whitespace, case-sensitive) must be one
  # of ALLOWED_HEADERS, the required ones must be present, none may
  # repeat, and every non-empty data line must carry exactly as many
  # cells as there are headers. A misspelt date column or a short row
  # therefore fails the file instead of silently becoming a whole-year
  # row. The cells are counted on a header-less parse, because Ruby's
  # CSV pads a short row with nils when it maps cells to headers. It
  # returns each row as a Hash keyed by stripped header name.
  module ConversionFactorPeriodColumns
    ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/
    ALLOWED_HEADERS = %w[locality conversion_factor wage_index effective_date end_date].freeze

    module_function

    def rows(io_or_string, required_headers:, error_class:)
      text = io_or_string.respond_to?(:read) ? io_or_string.read : io_or_string.to_s
      # Same BOM and `#` comment stripping as the parsers' read_csv.
      stripped = text.sub(/\A\xEF\xBB\xBF/, "").lines.reject { |l| l.lstrip.start_with?("#") }.join
      header_cells, *lines = CSV.parse(stripped)
      headers = (header_cells || []).map { |h| h.to_s.strip }
      check_headers!(headers, required_headers, error_class)

      lines.each_with_index.filter_map do |cells, index|
        next if cells.empty? # a blank line

        if cells.size != headers.size
          raise error_class, "data row #{index + 1} has #{cells.size} cells for #{headers.size} headers"
        end

        headers.zip(cells).to_h
      end
    end

    def check_headers!(headers, required_headers, error_class)
      missing = required_headers - headers
      raise error_class, "missing required columns: #{missing.join(', ')}; got: #{headers.inspect}" if missing.any?

      unknown = headers - ALLOWED_HEADERS
      raise error_class, "unknown conversion factor columns: #{unknown.inspect}; allowed: #{ALLOWED_HEADERS.join(', ')}" if unknown.any?

      repeated = headers.select { |h| headers.count(h) > 1 }.uniq
      raise error_class, "repeated conversion factor columns: #{repeated.inspect}" if repeated.any?
    end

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
