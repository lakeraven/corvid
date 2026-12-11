# frozen_string_literal: true

module Corvid
  # UNKNOWN means "could not determine". NOT_ENROLLED means "determined not
  # enrolled". Absence of data is never enrollment.
  module PayerEnrollment
    STATUSES = %w[
      NOT_ENROLLED
      DRAFT
      PROVISIONING
      LIVE
      REJECTED
      PROVIDER_ACTION_REQUIRED
      UNKNOWN
    ].freeze
    UNKNOWN = "UNKNOWN"
    LIVE = "LIVE"
    TRANSACTION_TYPES = %w[eligibility claim remittance].freeze

    def self.normalize_status(value)
      return value if value.is_a?(String) && STATUSES.include?(value)

      UNKNOWN
    end

    def self.live?(value)
      value.is_a?(String) && value == LIVE
    end
  end
end
