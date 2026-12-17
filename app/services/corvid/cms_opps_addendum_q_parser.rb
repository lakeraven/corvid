# frozen_string_literal: true

require "csv"
require "bigdecimal"

module Corvid
  # Parses the canonical CSV of OPPS Addendum Q tribal drug add-ons (#341):
  #
  #   calendar_year,hcpcs_code,facility_class,addon_payment
  #
  # Header row required, with exactly these four (stripped) names in any
  # order. A UTF-8 BOM and lines starting with "#" are ignored and blank
  # lines skipped. Strict: every row must have one field per header, a
  # calendar_year equal to the year being loaded, a five-character
  # alphanumeric HCPCS, a known facility class, and an add-on matching
  # AMOUNT_FORMAT that is greater than zero. Anything else raises
  # MalformedFileError, as do in-file duplicates and a file with no data
  # rows. A malformed file must fail the load, never become a $0 row.
  module CmsOppsAddendumQParser
    REQUIRED_HEADERS = %w[calendar_year hcpcs_code facility_class addon_payment].freeze
    YEAR_FORMAT = /\A\d+\z/
    HCPCS_FORMAT = /\A[A-Z0-9]{5}\z/
    # Optional "$", then plain digits or comma-grouped thousands, then
    # optionally "." and one or two digits. More than two decimals is
    # refused rather than rounded into the numeric(12,2) column.
    AMOUNT_FORMAT = /\A\$?(?:\d+|\d{1,3}(?:,\d{3})+)(?:\.\d{1,2})?\z/

    class MalformedFileError < StandardError; end

    class << self
      def parse(io_or_string, calendar_year:)
        header, *records = read_rows(io_or_string)
        headers = check_headers!(header)

        seen = {}
        rows = records.each_with_index.filter_map do |fields, index|
          next if fields.all? { |f| f.to_s.strip.empty? }

          line = index + 2
          if fields.size != headers.size
            raise MalformedFileError, "row #{line} has #{fields.size} fields, header has #{headers.size}"
          end

          parsed = parse_row(headers.zip(fields).to_h, calendar_year, line)
          key = parsed.values_at(:hcpcs_code, :facility_class)
          raise MalformedFileError, "duplicate hcpcs_code/facility_class #{key.inspect} in row #{line}" if seen[key]

          seen[key] = true
          parsed
        end
        raise MalformedFileError, "no data rows" if rows.empty?

        rows
      end

      private

      def read_rows(io_or_string)
        text = io_or_string.respond_to?(:read) ? io_or_string.read : io_or_string.to_s
        text = text.dup.force_encoding(Encoding::UTF_8)
        raise MalformedFileError, "file is not valid UTF-8" unless text.valid_encoding?

        text = text.delete_prefix("\uFEFF")
        stripped = text.lines.reject { |l| l.lstrip.start_with?("#") }.join
        CSV.parse(stripped).reject(&:empty?)
      rescue CSV::MalformedCSVError => e
        raise MalformedFileError, "malformed CSV: #{e.message}"
      end

      def check_headers!(header)
        headers = Array(header).map { |h| h.to_s.strip }
        missing = REQUIRED_HEADERS - headers
        unknown = headers - REQUIRED_HEADERS
        duplicated = headers.select { |h| headers.count(h) > 1 }.uniq
        if missing.any? || unknown.any? || duplicated.any?
          raise MalformedFileError,
                "header must be #{REQUIRED_HEADERS.join(',')}; missing: #{missing.inspect}, " \
                "unknown: #{unknown.inspect}, duplicated: #{duplicated.inspect}"
        end

        headers
      end

      def parse_row(row, calendar_year, line)
        check_year!(row["calendar_year"], calendar_year, line)

        hcpcs = row["hcpcs_code"].to_s.strip.upcase
        unless hcpcs.match?(HCPCS_FORMAT)
          raise MalformedFileError, "hcpcs_code=#{row['hcpcs_code'].inspect} in row #{line} is not 5 alphanumerics"
        end

        facility_class = row["facility_class"].to_s.strip.downcase
        unless OppsTribalDrugAddon::FACILITY_CLASSES.include?(facility_class)
          raise MalformedFileError, "unknown facility_class=#{row['facility_class'].inspect} in row #{line}"
        end

        {
          calendar_year: calendar_year,
          hcpcs_code: hcpcs,
          facility_class: facility_class,
          addon_payment: parse_amount(row["addon_payment"], line)
        }
      end

      def check_year!(raw, calendar_year, line)
        year = raw.to_s.strip
        return if year.match?(YEAR_FORMAT) && Integer(year, 10) == calendar_year

        raise MalformedFileError,
              "calendar_year=#{raw.inspect} in row #{line} does not match the year being loaded (#{calendar_year})"
      end

      def parse_amount(raw, line)
        cleaned = raw.to_s.strip
        unless cleaned.match?(AMOUNT_FORMAT)
          raise MalformedFileError, "could not parse addon_payment=#{raw.inspect} in row #{line} as a dollar amount"
        end

        amount = BigDecimal(cleaned.delete("$,"))
        raise MalformedFileError, "addon_payment must be > 0 in row #{line}, got #{raw.inspect}" unless amount.positive?

        amount
      end
    end
  end
end
