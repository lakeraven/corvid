# frozen_string_literal: true

module Corvid
  # One recorded credentialing fact for a provider with a payer (corvid#147).
  # Codes and opaque tokens only: the provider and payer identifiers, the
  # NPI, the enrollment status, the day the NPI was verified, the
  # enrollment window, and the day the fact was known.
  #
  # A nil npi_verified_on means the NPI has not been verified, never that
  # it was. A missing row is not a row: nothing was recorded.
  #
  # Append-only. A later fact is a new row. The current fact for a provider
  # and payer is the row with the latest as_of_on, and the highest id when
  # two rows share that day. The original row is never edited or deleted.
  #
  # provider_identifier, payer_identifier, and npi are read before the
  # string column casts them. A number, a symbol, an array, a blank, or a
  # padded value is a validation error rather than coerced, as is an
  # identifier that is not valid UTF-8 or that contains a NUL byte.
  #
  # Dates fail closed. Each date accepts a Date on the default reform
  # (Date::ITALY) with no fractional day, or an ISO-8601 calendar date
  # (YYYY-MM-DD) that Date.valid_civil? accepts. A Time, a DateTime, a
  # Julian or proleptic-Gregorian Date, a locale date, an impossible day,
  # or any other value is a validation error rather than stored as a blank
  # or a guess. as_of_on must fall on 2000-01-01 or later and not after
  # today. An npi_verified_on, when present, has the same floor and may not
  # be after as_of_on.
  class ProviderCredential < ::ActiveRecord::Base
    self.table_name = "corvid_provider_credentials"

    include TenantScoped

    # Same set as corvid_provider_credentials_enrollment_status_check.
    ENROLLMENT_STATUSES = %w[enrolled pending denied terminated].freeze

    DATE_ATTRIBUTES = %i[npi_verified_on effective_on expires_on as_of_on].freeze

    # The earliest as_of_on or npi_verified_on accepted. An earlier value is
    # a mistyped or mis-parsed date, not a fact this system records.
    EARLIEST_ON = ::Date.new(2000, 1, 1).freeze

    # The only string form accepted for a date. Other forms, such as
    # 03/04/2026, are ambiguous, and an impossible day such as 30 February
    # must not roll forward into a real date.
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/

    # Whether a provider is credentialed with a payer on a day. reason is
    # the first check that failed, or :credentialed. A missing record, an
    # unverified NPI, an invalid NPI, or a current row whose as_of_on is
    # after today or after the day the row was written (:future_record) is
    # :could_not_determine; a known
    # enrollment that does not cover the day is :not_credentialed.
    Status = ::Data.define(:reason)

    class Status
      DETERMINATIONS = {
        credentialed: :credentialed,
        no_record: :could_not_determine,
        future_record: :could_not_determine,
        npi_unverified: :could_not_determine,
        npi_invalid: :could_not_determine,
        not_enrolled: :not_credentialed,
        not_yet_effective: :not_credentialed,
        expired: :not_credentialed
      }.freeze

      def credentialed?
        reason == :credentialed
      end

      def determination
        DETERMINATIONS.fetch(reason)
      end
    end

    # The identifiers are not in this presence check: blank? raises on an
    # invalid byte sequence, so identifiers_are_trimmed_strings owns them.
    validates :npi, :enrollment_status, :effective_on, :expires_on, :as_of_on, presence: true
    validates :enrollment_status, inclusion: { in: ENROLLMENT_STATUSES }
    validate :identifiers_are_trimmed_strings
    validate :npi_is_valid
    validate :dates_parseable
    validate :as_of_on_in_range
    validate :npi_verified_on_in_range
    validate :expires_on_not_before_effective_on

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    # The credentialing status of one provider with one payer on a day,
    # read from the current row in the current tenant. Not wired into
    # referral routing in this slice.
    #
    # The identifiers must be non-blank UTF-8 Strings in a valid encoding
    # without a NUL byte, and on must be a Date on the default reform with
    # no fractional day (not a DateTime, a Time, or a Julian or
    # proleptic-Gregorian Date). Anything else raises ArgumentError with a
    # fixed message that does not include the caller's value.
    #
    # A current row with as_of_on after today, or after the day it was
    # written (created_at in the application zone), is :future_record. A
    # row dated later than the day it was written was never valid, so it
    # stays :future_record once that day arrives. An older row is not
    # consulted in its place.
    #
    # The query ignores any relation, order, or unscoped block the caller
    # is in, and always reads the current tenant only.
    def self.status_for(provider_identifier:, payer_identifier:, on:)
      unless acceptable_identifier?(provider_identifier) && acceptable_identifier?(payer_identifier) &&
             on.instance_of?(::Date) && calendar_date(on) == on
        raise ArgumentError, "provider_identifier and payer_identifier must be non-blank Strings and on must be a Date"
      end

      current = unscoped.where(tenant_identifier: Corvid::TenantContext.require_tenant!)
                        .where(provider_identifier: provider_identifier, payer_identifier: payer_identifier)
                        .reorder(as_of_on: :desc, id: :desc).first
      Status.new(reason: reason_for(current, on))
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

    class << self
      private

      # A non-blank UTF-8 String in a valid encoding without a NUL byte, and
      # when trimmed is set, equal to its own strip. The encoding is checked
      # before strip or include? so no value can raise here.
      def acceptable_identifier?(value, trimmed: false)
        return false unless value.instance_of?(::String)
        return false unless value.encoding == ::Encoding::UTF_8 && value.valid_encoding?
        return false if value.include?("\u0000")

        stripped = value.strip
        !stripped.empty? && (!trimmed || value == stripped)
      end

      def iso_calendar_date(value)
        match = ISO_DATE.match(value)
        return if match.nil?

        year = match[:year].to_i
        month = match[:month].to_i
        day = match[:day].to_i
        return unless ::Date.valid_civil?(year, month, day)

        ::Date.new(year, month, day)
      end

      def reason_for(current, on)
        return :no_record if current.nil?
        return :future_record if current.as_of_on > ::Date.current ||
                                 current.as_of_on > current.created_at.in_time_zone.to_date
        return :npi_invalid unless Npi.valid?(current.npi)
        return :npi_unverified if current.npi_verified_on.nil?
        return :npi_unverified if on < current.npi_verified_on
        return :not_enrolled unless current.enrollment_status == "enrolled"
        return :not_yet_effective if on < current.effective_on
        return :expired if on > current.expires_on

        :credentialed
      end
    end

    private

    def identifiers_are_trimmed_strings
      %i[provider_identifier payer_identifier].each do |attribute|
        raw = public_send(:"#{attribute}_before_type_cast")
        next if self.class.send(:acceptable_identifier?, raw, trimmed: true)

        errors.add(attribute, "must be a non-blank UTF-8 String without padding or a NUL byte")
      end
    end

    def npi_is_valid
      raw = npi_before_type_cast
      return if raw.nil? || Npi.valid?(raw)

      errors.add(:npi, "is not a valid NPI")
    end

    def dates_parseable
      DATE_ATTRIBUTES.each do |attribute|
        next if public_send(:"#{attribute}_before_type_cast").nil? || accepted_on(attribute)

        errors.add(attribute, "is not a valid date")
      end
    end

    def as_of_on_in_range
      date = accepted_on(:as_of_on)
      return if date.nil?

      errors.add(:as_of_on, "cannot be in the future") if date > ::Date.current
      errors.add(:as_of_on, "is before 2000-01-01") if date < EARLIEST_ON
    end

    def npi_verified_on_in_range
      verified = accepted_on(:npi_verified_on)
      return if verified.nil?

      errors.add(:npi_verified_on, "is before 2000-01-01") if verified < EARLIEST_ON
      as_of = accepted_on(:as_of_on)
      return if as_of.nil? || verified <= as_of

      errors.add(:npi_verified_on, "must be on or before as_of_on")
    end

    def expires_on_not_before_effective_on
      effective = accepted_on(:effective_on)
      expires = accepted_on(:expires_on)
      return if effective.nil? || expires.nil? || expires >= effective

      errors.add(:expires_on, "must be on or after effective_on")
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
