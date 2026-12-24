# frozen_string_literal: true

module Corvid
  # A payer determination recorded by staff when electronic eligibility
  # verification is silent (corvid#1230). Only a negative answer can be
  # recorded, always with the contact channel and the recorder. Rows are
  # append-only: the check carries the current answer, and a later
  # electronic verification supersedes it without removing this history.
  class AlternateResourceDetermination < ::ActiveRecord::Base
    self.table_name = "corvid_alternate_resource_determinations"

    # Same sets the Postgres CHECKs allow.
    STATUSES = %w[not_enrolled denied].freeze
    SOURCES = %w[payer_phone_call written_denial payer_portal].freeze

    # The earliest determined_on accepted (also
    # corvid_ar_determinations_determined_on_check).
    EARLIEST_DETERMINED_ON = ::Date.new(2000, 1, 1).freeze

    belongs_to :alternate_resource_check, class_name: "Corvid::AlternateResourceCheck"

    validates :status, inclusion: { in: STATUSES }
    validates :source, inclusion: { in: SOURCES }
    validates :recorded_by_identifier, presence: true
    validates :recorded_at, presence: true
    validate :determined_on_valid

    def readonly?
      persisted? || super
    end

    private

    # determined_on is the day the payer answered. Only an exact Date is
    # accepted: a String, Time or DateTime is refused rather than cast.
    def determined_on_valid
      raw = determined_on_before_type_cast
      if raw.nil?
        errors.add(:determined_on, :blank)
      elsif !raw.instance_of?(::Date)
        errors.add(:determined_on, "must be a Date")
      elsif raw > ::Date.current
        errors.add(:determined_on, "cannot be in the future")
      elsif raw < EARLIEST_DETERMINED_ON
        errors.add(:determined_on, "is before 2000-01-01")
      end
    end
  end
end
