# frozen_string_literal: true

module Corvid
  # corvid#420: a Medicaid Indian exemption status stated by staff from
  # documentary evidence. Rows are append-only. The current status is the
  # latest recorded_at, and the higher id when those times tie.
  #
  # This records that stated status. It is not the 42 CFR 447.51
  # determination (#622). Nothing here infers exemption from race, ethnicity,
  # or self-report. No row yields value "unknown" and reason :no_record.
  # That absence is never read as not_exempt.
  class MedicaidExemptionRecord < ::ActiveRecord::Base
    self.table_name = "corvid_medicaid_exemption_records"

    include TenantScoped

    # Same sets as the corvid_medicaid_exemption_records_*_check constraints.
    STATUSES = %w[exempt not_exempt unknown].freeze
    BASES = %w[
      tribal_enrollment_document ihs_eligibility_record state_medicaid_record other_documentary_evidence
    ].freeze

    # How far ahead of the server clock recorded_at may be. A later value is
    # a mistyped time, not a status that was recorded.
    FUTURE_TOLERANCE = 5.minutes

    # value is a STATUSES string. reason is :recorded or :no_record.
    # record is the current row, or nil when none exists.
    Status = Data.define(:value, :reason, :record) do
      def exempt?
        value == "exempt"
      end
    end

    validates :status, presence: true, inclusion: { in: STATUSES }
    validates :basis, presence: true, inclusion: { in: BASES }
    validates :evidence_token, :person_identifier, :recorded_by_identifier, :recorded_at, presence: true
    validate :recorded_at_not_too_far_ahead

    # person_identifier and evidence_token are PHI-bearing. Keep them out of
    # inspect, logs that print the record, and exception messages that dump it.
    self.filter_attributes += %w[person_identifier evidence_token]

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    class << self
      def status_for(person_identifier)
        raise ArgumentError, "person_identifier is blank" if person_identifier.blank?

        status_result(current_for([ person_identifier ])[person_identifier])
      end

      # One current row per person_identifier: latest recorded_at, then
      # highest id. People with no row are absent from the hash. Callers
      # must treat a missing key as unknown, never as not_exempt.
      def current_for(person_identifiers)
        identifiers = Array(person_identifiers).uniq
        return {} if identifiers.empty?

        current_rows(identifiers).index_by(&:person_identifier)
      end

      private

      def status_result(record)
        if record
          Status.new(value: record.status, reason: :recorded, record: record)
        else
          Status.new(value: "unknown", reason: :no_record, record: nil)
        end
      end

      def current_rows(person_identifiers)
        select("DISTINCT ON (person_identifier) #{table_name}.*")
          .where(person_identifier: person_identifiers)
          .reorder(Arel.sql("person_identifier, recorded_at DESC, id DESC"))
      end
    end

    # A saved row is the statement that was recorded. A correction is a new
    # row, so a persisted record accepts no update and no destroy.
    def readonly?
      persisted?
    end

    private

    def recorded_at_not_too_far_ahead
      return unless recorded_at.acts_like?(:time)
      return if recorded_at <= Time.current + FUTURE_TOLERANCE

      errors.add(:recorded_at, "is more than 5 minutes ahead of now")
    end
  end
end
