# frozen_string_literal: true

require "digest"
require "uri"

module Corvid
  # Loads one calendar year of OPPS Addendum Q tribal drug add-ons (#341)
  # from a published file. The SHA-256 of the file bytes must match the
  # expected checksum before anything is parsed; the year is then replaced
  # whole in one transaction. When called inside a caller's transaction
  # the replace runs in its own savepoint (requires_new), so a failure
  # rolls back to that savepoint even if the caller rescues and carries
  # on. Any failure raises and leaves existing rows unchanged.
  #
  # Inside that transaction a pg_advisory_xact_lock keyed on
  # (ADVISORY_LOCK_NAMESPACE, calendar_year) is taken before the delete,
  # so two concurrent loads of one year serialize and loads of other
  # years do not share the lock. It is released at commit or rollback.
  module OppsTribalDrugAddonLoader
    YEAR_RANGE = (2000..2100)
    SHA256_FORMAT = /\A[0-9a-f]{64}\z/
    # First key of pg_advisory_xact_lock(int, int); the issue number.
    ADVISORY_LOCK_NAMESPACE = 341

    class ChecksumMismatch < StandardError; end

    Result = Struct.new(:row_count, :calendar_year, :source_checksum_sha256, keyword_init: true)

    class << self
      def load!(path:, calendar_year:, source_url:, expected_sha256:, release_label:)
        source_url = source_url.to_s.strip
        release_label = release_label.strip if release_label.is_a?(String)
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

        OppsTribalDrugAddon.transaction(requires_new: true) do
          lock_year!(calendar_year)
          OppsTribalDrugAddon.where(calendar_year: calendar_year).delete_all
          OppsTribalDrugAddon.insert_all!(records)
        end

        Result.new(row_count: records.size, calendar_year: calendar_year, source_checksum_sha256: actual)
      end

      private

      def lock_year!(calendar_year)
        sql = OppsTribalDrugAddon.sanitize_sql_array(
          [ "SELECT pg_advisory_xact_lock(?, ?)", ADVISORY_LOCK_NAMESPACE, calendar_year ]
        )
        OppsTribalDrugAddon.with_connection do |connection|
          result = connection.execute(sql, "OPPS Addendum Q calendar year lock")
          result.clear if result.respond_to?(:clear)
        end
      end

      def validate_args!(calendar_year, source_url, expected_sha256, release_label)
        unless calendar_year.is_a?(Integer) && YEAR_RANGE.cover?(calendar_year)
          raise ArgumentError, "calendar_year must be an Integer in #{YEAR_RANGE}, got #{calendar_year.inspect}"
        end
        unless https_url?(source_url)
          raise ArgumentError, "source_url must be an https URL with a host, got #{source_url.inspect}"
        end
        unless release_label.is_a?(String) && !release_label.empty?
          raise ArgumentError, "release_label must be a non-blank String, got #{release_label.inspect}"
        end
        raise ArgumentError, "release_label must not contain a NUL byte" if release_label.include?("\u0000")

        expected = expected_sha256.to_s.strip.downcase
        raise ArgumentError, "expected_sha256 must be 64 hex characters" unless expected.match?(SHA256_FORMAT)

        expected
      end

      def https_url?(url)
        uri = URI.parse(url)
        uri.is_a?(URI::HTTPS) && !uri.host.to_s.empty?
      rescue URI::InvalidURIError
        false
      end
    end
  end
end
