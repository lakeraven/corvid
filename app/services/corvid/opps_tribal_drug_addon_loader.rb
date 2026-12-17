# frozen_string_literal: true

require "digest"

module Corvid
  # Loads one calendar year of OPPS Addendum Q tribal drug add-ons (#341)
  # from a published file. The SHA-256 of the file bytes must match the
  # expected checksum before anything is parsed; the year is then replaced
  # whole in one transaction. Any failure raises and leaves existing rows
  # unchanged.
  module OppsTribalDrugAddonLoader
    YEAR_RANGE = (2000..2100)
    SHA256_FORMAT = /\A[0-9a-f]{64}\z/

    class ChecksumMismatch < StandardError; end

    Result = Struct.new(:row_count, :calendar_year, :source_checksum_sha256, keyword_init: true)

    class << self
      def load!(path:, calendar_year:, source_url:, expected_sha256:, release_label:)
        expected = validate_args!(calendar_year, source_url, expected_sha256, release_label)

        bytes = File.binread(path)
        actual = Digest::SHA256.hexdigest(bytes)
        raise ChecksumMismatch, "SHA-256 of #{path} is #{actual}, expected #{expected}" unless actual == expected

        rows = CmsOppsAddendumQParser.parse(bytes, calendar_year: calendar_year)
        now = Time.current
        records = rows.map do |row|
          row.merge(release_label: release_label, source_url: source_url,
                    source_checksum_sha256: actual, created_at: now, updated_at: now)
        end

        OppsTribalDrugAddon.transaction do
          OppsTribalDrugAddon.where(calendar_year: calendar_year).delete_all
          OppsTribalDrugAddon.insert_all!(records)
        end

        Result.new(row_count: records.size, calendar_year: calendar_year, source_checksum_sha256: actual)
      end

      private

      def validate_args!(calendar_year, source_url, expected_sha256, release_label)
        unless calendar_year.is_a?(Integer) && YEAR_RANGE.cover?(calendar_year)
          raise ArgumentError, "calendar_year must be an Integer in #{YEAR_RANGE}, got #{calendar_year.inspect}"
        end
        unless source_url.to_s.strip.start_with?("https://")
          raise ArgumentError, "source_url must be an https URL, got #{source_url.inspect}"
        end
        raise ArgumentError, "release_label must be present" if release_label.to_s.strip.empty?

        expected = expected_sha256.to_s.strip.downcase
        raise ArgumentError, "expected_sha256 must be 64 hex characters" unless expected.match?(SHA256_FORMAT)

        expected
      end
    end
  end
end
