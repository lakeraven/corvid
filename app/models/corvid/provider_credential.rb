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
  # padded value is a validation error rather than coerced.
  class ProviderCredential < ::ActiveRecord::Base
    self.table_name = "corvid_provider_credentials"

    include TenantScoped

    # Same set as corvid_provider_credentials_enrollment_status_check.
    ENROLLMENT_STATUSES = %w[enrolled pending denied terminated].freeze

    # Whether a provider is credentialed with a payer on a day. reason is
    # the first check that failed, or :credentialed. A missing record, an
    # unverified NPI, or an invalid NPI is :could_not_determine; a known
    # enrollment that does not cover the day is :not_credentialed.
    Status = ::Data.define(:reason)

    class Status
      DETERMINATIONS = {
        credentialed: :credentialed,
        no_record: :could_not_determine,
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

    validates :provider_identifier, :npi, :payer_identifier, :enrollment_status,
              :effective_on, :expires_on, :as_of_on, presence: true
    validates :enrollment_status, inclusion: { in: ENROLLMENT_STATUSES }
    validate :identifiers_are_trimmed_strings
    validate :npi_is_valid
    validate :expires_on_not_before_effective_on

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    # The credentialing status of one provider with one payer on a day,
    # read from the current row in the current tenant. Not wired into
    # referral routing in this slice.
    #
    # The identifiers must be non-blank Strings and on must be a Date (not
    # a DateTime or Time). Anything else raises ArgumentError with a fixed
    # message that does not include the caller's value.
    def self.status_for(provider_identifier:, payer_identifier:, on:)
      unless non_blank_string?(provider_identifier) && non_blank_string?(payer_identifier) &&
             on.instance_of?(::Date)
        raise ArgumentError, "provider_identifier and payer_identifier must be non-blank Strings and on must be a Date"
      end

      current = where(provider_identifier: provider_identifier, payer_identifier: payer_identifier)
                .order(as_of_on: :desc, id: :desc).first
      Status.new(reason: reason_for(current, on))
    end

    class << self
      private

      def non_blank_string?(value)
        value.instance_of?(::String) && !value.strip.empty?
      end

      def reason_for(current, on)
        return :no_record if current.nil?
        return :npi_invalid unless Npi.valid?(current.npi)
        return :npi_unverified if current.npi_verified_on.nil?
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
        next if raw.nil?
        next if raw.instance_of?(::String) && !raw.strip.empty? && raw == raw.strip

        errors.add(attribute, "must be a non-blank String without padding")
      end
    end

    def npi_is_valid
      raw = npi_before_type_cast
      return if raw.nil? || Npi.valid?(raw)

      errors.add(:npi, "is not a valid NPI")
    end

    def expires_on_not_before_effective_on
      return if effective_on.nil? || expires_on.nil? || expires_on >= effective_on

      errors.add(:expires_on, "must be on or after effective_on")
    end
  end
end
