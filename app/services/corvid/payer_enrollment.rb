# frozen_string_literal: true

module Corvid
  # UNKNOWN means "could not determine". NOT_ENROLLED means "determined not
  # enrolled". Absence of data is never enrollment. normalize_status returns
  # the canonical frozen STATUSES entry when the value is a String whose
  # content is a known status, and UNKNOWN otherwise. live? is true only
  # when that entry is LIVE.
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
    STATUS_INDEX = STATUSES.index_by(&:itself).freeze
    UNKNOWN = STATUS_INDEX.fetch("UNKNOWN")
    LIVE = STATUS_INDEX.fetch("LIVE")
    TRANSACTION_TYPES = %w[eligibility claim remittance].freeze

    def self.normalize_status(value)
      return UNKNOWN unless String === value

      STATUS_INDEX[String.new(value)] || UNKNOWN
    end

    def self.live?(value)
      normalize_status(value).equal?(LIVE)
    end
  end
end
