# frozen_string_literal: true

require "csv"
require "bigdecimal"

module Corvid
  # Parses the canonical CSV of OPPS Addendum Q tribal drug add-ons (#341):
  #
  #   calendar_year,hcpcs_code,facility_class,addon_payment
  #
  # The file is read line by line (LF or CRLF; a bare CR anywhere is
  # refused) so every error names the physical 1-based line. A UTF-8 BOM
  # is ignored. Lines starting with "#" are comments only before the
  # header; after it, a line whose first field starts with "#" is refused
  # rather than silently dropped. Truly empty lines are skipped anywhere.
  #
  # The header must hold exactly these four (stripped) names in any
  # order. Every data row must have one field per header, no control
  # characters, a calendar_year equal to the year being loaded, a
  # five-character ASCII alphanumeric HCPCS, a known facility class, and
  # an add-on matching AMOUNT_FORMAT that is greater than zero and below
  # AMOUNT_LIMIT. Anything else raises MalformedFileError, as do in-file
  # duplicates and a file with no data rows. A malformed file must fail
  # the load, never become a $0 row or lose a row.
  module CmsOppsAddendumQParser
    REQUIRED_HEADERS = %w[calendar_year hcpcs_code facility_class addon_payment].freeze
    YEAR_FORMAT = /\A\d+\z/
    HCPCS_FORMAT = /\A[A-Za-z0-9]{5}\z/
    CONTROL_CHARACTER = /[[:cntrl:]]/
    # Optional "$", then "0" or digits without a leading zero, plain or
    # comma-grouped in thousands, then optionally "." and one or two
    # digits. More than two decimals is refused rather than rounded into
    # the numeric(12,2) column.
    AMOUNT_FORMAT = /\A\$?(?:0|[1-9]\d*|[1-9]\d{0,2}(?:,\d{3})+)(?:\.\d{1,2})?\z/
    # numeric(12,2) holds at most 9,999,999,999.99.
    AMOUNT_LIMIT = BigDecimal("10000000000")

    class MalformedFileError < StandardError; end

    class << self
      def parse(io_or_string, calendar_year:)
        headers = nil
        seen = {}
        rows = []

        each_line(io_or_string) do |line, number|
          next if line.empty?

          if headers.nil?
            next if line.lstrip.start_with?("#")

            headers = check_headers!(split(line, number), number)
            next
          end

          fields = split(line, number)
          check_fields!(fields, headers, number)
          parsed = parse_row(headers.zip(fields).to_h, calendar_year, number)
          key = parsed.values_at(:hcpcs_code, :facility_class)
          raise MalformedFileError, "duplicate hcpcs_code/facility_class #{key.inspect} on line #{number}" if seen[key]

          seen[key] = true
          rows << parsed
        end

        check_headers!([], 1) if headers.nil?
        raise MalformedFileError, "no data rows" if rows.empty?

        rows
      end

      private

      def each_line(io_or_string)
        text = io_or_string.respond_to?(:read) ? io_or_string.read : io_or_string.to_s
        text = text.dup.force_encoding(Encoding::UTF_8)
        raise MalformedFileError, "file is not valid UTF-8" unless text.valid_encoding?

        text = text.delete_prefix("\uFEFF")
        text.split(/\r\n|\n/, -1).each_with_index do |line, index|
          raise MalformedFileError, "bare carriage return on line #{index + 1}" if line.include?("\r")

          yield line, index + 1
        end
      end

      def split(line, number)
        if line.match?(CONTROL_CHARACTER)
          raise MalformedFileError, "control character on line #{number}"
        end

        CSV.parse_line(line) || []
      rescue CSV::MalformedCSVError => e
        raise MalformedFileError, "malformed CSV on line #{number}: #{e.message}"
      end

      def check_headers!(header, number)
        headers = header.map { |h| h.to_s.strip }
        missing = REQUIRED_HEADERS - headers
        unknown = headers - REQUIRED_HEADERS
        duplicated = headers.select { |h| headers.count(h) > 1 }.uniq
        if missing.any? || unknown.any? || duplicated.any?
          raise MalformedFileError,
                "header on line #{number} must be #{REQUIRED_HEADERS.join(',')}; missing: #{missing.inspect}, " \
                "unknown: #{unknown.inspect}, duplicated: #{duplicated.inspect}"
        end

        headers
      end

      def check_fields!(fields, headers, number)
        if fields.first.to_s.lstrip.start_with?("#")
          raise MalformedFileError, "comment on line #{number}: comments are only allowed before the header"
        end
        if fields.all? { |f| f.to_s.strip.empty? }
          raise MalformedFileError, "line #{number} has no values"
        end
        return if fields.size == headers.size

        raise MalformedFileError, "line #{number} has #{fields.size} fields, header has #{headers.size}"
      end

      def parse_row(row, calendar_year, number)
        check_year!(row["calendar_year"], calendar_year, number)

        raw_hcpcs = row["hcpcs_code"].to_s.strip
        unless raw_hcpcs.match?(HCPCS_FORMAT)
          raise MalformedFileError, "hcpcs_code=#{row['hcpcs_code'].inspect} on line #{number} is not 5 alphanumerics"
        end

        facility_class = row["facility_class"].to_s.strip.downcase
        unless OppsTribalDrugAddon::FACILITY_CLASSES.include?(facility_class)
          raise MalformedFileError, "unknown facility_class=#{row['facility_class'].inspect} on line #{number}"
        end

        {
          calendar_year: calendar_year,
          hcpcs_code: raw_hcpcs.upcase,
          facility_class: facility_class,
          addon_payment: parse_amount(row["addon_payment"], number)
        }
      end

      def check_year!(raw, calendar_year, number)
        year = raw.to_s.strip
        return if year.match?(YEAR_FORMAT) && Integer(year, 10) == calendar_year

        raise MalformedFileError,
              "calendar_year=#{raw.inspect} on line #{number} does not match the year being loaded (#{calendar_year})"
      end

      def parse_amount(raw, number)
        cleaned = raw.to_s.strip
        unless cleaned.match?(AMOUNT_FORMAT)
          raise MalformedFileError, "could not parse addon_payment=#{raw.inspect} on line #{number} as a dollar amount"
        end

        amount = BigDecimal(cleaned.delete("$,"))
        unless amount.positive? && amount < AMOUNT_LIMIT
          raise MalformedFileError,
                "addon_payment on line #{number} must be > 0 and < #{AMOUNT_LIMIT.to_i}, got #{raw.inspect}"
        end

        amount
      end
    end
  end
end
