# frozen_string_literal: true

require "csv"
require "bigdecimal"

module Corvid
  # Parses the canonical CSV of OPPS Addendum Q tribal drug add-ons (#341):
  #
  #   hcpcs_code,facility_class,addon_payment
  #
  # Header row required; a UTF-8 BOM and lines starting with "#" are
  # ignored and blank lines skipped. Strict: any row that cannot be read
  # as a positive BigDecimal add-on for a known facility class raises
  # MalformedFileError, as do in-file duplicates and a file with no data
  # rows. A malformed file must fail the load, never become a $0 row.
  module CmsOppsAddendumQParser
    REQUIRED_HEADERS = %w[hcpcs_code facility_class addon_payment].freeze
    DECIMAL_FORMAT = /\A-?\d+(\.\d+)?\z/

    class MalformedFileError < StandardError; end

    class << self
      def parse(io_or_string, calendar_year:)
        seen = {}
        rows = read_csv(io_or_string).filter_map do |row|
          next if row.fields.all? { |f| f.to_s.strip.empty? }

          parsed = parse_row(row, calendar_year)
          key = parsed.values_at(:hcpcs_code, :facility_class)
          raise MalformedFileError, "duplicate hcpcs_code/facility_class #{key.inspect}" if seen[key]

          seen[key] = true
          parsed
        end
        raise MalformedFileError, "no data rows" if rows.empty?

        rows
      end

      private

      def parse_row(row, calendar_year)
        hcpcs = row["hcpcs_code"].to_s.strip.upcase
        raise MalformedFileError, "blank hcpcs_code in row #{row.to_h.inspect}" if hcpcs.empty?

        facility_class = row["facility_class"].to_s.strip.downcase
        unless OppsTribalDrugAddon::FACILITY_CLASSES.include?(facility_class)
          raise MalformedFileError, "unknown facility_class=#{row['facility_class'].inspect} for #{hcpcs}"
        end

        {
          calendar_year: calendar_year,
          hcpcs_code: hcpcs,
          facility_class: facility_class,
          addon_payment: parse_amount(row["addon_payment"], hcpcs)
        }
      end

      def read_csv(io_or_string)
        text = io_or_string.respond_to?(:read) ? io_or_string.read : io_or_string.to_s
        text = text.dup.force_encoding(Encoding::UTF_8)
        raise MalformedFileError, "file is not valid UTF-8" unless text.valid_encoding?

        text = text.delete_prefix("\uFEFF")
        stripped = text.lines.reject { |l| l.lstrip.start_with?("#") }.join
        table = CSV.parse(stripped, headers: true)
        headers = (table.headers || []).map { |h| h.to_s.strip }
        missing = REQUIRED_HEADERS - headers
        if missing.any?
          raise MalformedFileError, "missing required columns: #{missing.join(', ')}; got: #{headers.inspect}"
        end

        table
      rescue CSV::MalformedCSVError => e
        raise MalformedFileError, "malformed CSV: #{e.message}"
      end

      def parse_amount(raw, hcpcs)
        cleaned = raw.to_s.strip.delete(",").sub(/\A\$/, "")
        unless cleaned.match?(DECIMAL_FORMAT)
          raise MalformedFileError, "could not parse addon_payment=#{raw.inspect} as decimal for #{hcpcs}"
        end

        amount = BigDecimal(cleaned)
        raise MalformedFileError, "addon_payment must be > 0 for #{hcpcs}, got #{raw.inspect}" unless amount.positive?

        amount
      end
    end
  end
end
