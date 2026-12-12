# frozen_string_literal: true

module Corvid
  # corvid#420: a Medicaid Indian exemption status stated by staff from
  # documentary evidence. Rows are append-only. The current status is the
  # latest recorded_at, and the higher id when those times tie.
  #
  # Instance paths are refused: a persisted row accepts no update, delete,
  # or destroy. Relation-level bulk SQL (update_all, delete_all, insert_all)
  # is outside the model's guard, as for the repo's other append-only models.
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

    # The earliest recorded_at accepted. A status recorded in this system
    # postdates it, so an earlier value is a mistyped or mis-parsed time
    # (such as a two-digit year), not a status that was recorded.
    RECORDED_AT_FLOOR = Time.utc(2000, 1, 1).freeze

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
    validate :recorded_at_in_plausible_range

    # person_identifier and evidence_token are PHI-bearing. Keep them out of
    # inspect, logs that print the record, and exception messages that dump it.
    self.filter_attributes += %w[person_identifier evidence_token]

    class << self
      def status_for(person_identifier)
        identifier = normalized_person_identifier(person_identifier)
        raise ArgumentError, "person_identifier is blank" if identifier.blank?

        status_result(current_for([ identifier ])[identifier])
      end

      # One current row per person_identifier: latest recorded_at, then
      # highest id. People with no row are absent from the hash. Callers
      # must treat a missing key as unknown, never as not_exempt.
      # Identifiers are stringified before the query and the hash is keyed
      # by that string, so a symbol finds the same row as its text.
      def current_for(person_identifiers)
        identifiers = normalized_person_identifiers(person_identifiers)
        return {} if identifiers.empty?

        current_rows(identifiers).index_by(&:person_identifier)
      end

      private

      def normalized_person_identifier(person_identifier)
        person_identifier.to_s.strip
      end

      def normalized_person_identifiers(person_identifiers)
        Array(person_identifiers).filter_map { |identifier| normalized_person_identifier(identifier).presence }.uniq
      end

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

    # delete skips readonly? and runs no callbacks. A persisted row is still
    # the statement that was recorded, so it is refused with the same error
    # Rails uses for the other writes.
    def delete
      raise ActiveRecord::ReadOnlyRecord, "#{self.class} is marked as readonly" if persisted?

      super
    end

    private

    # A cast value that is not a time (a Float infinity from "infinity" or
    # "-infinity") cannot be placed in range, so it is refused here rather
    # than let through unchecked.
    def recorded_at_in_plausible_range
      return if recorded_at.nil?

      unless recorded_at_time?
        errors.add(:recorded_at, "is not a valid time")
        return
      end

      if recorded_at > Time.current + FUTURE_TOLERANCE
        errors.add(:recorded_at, "is more than 5 minutes ahead of now")
      elsif recorded_at < RECORDED_AT_FLOOR
        errors.add(:recorded_at, "is too early to be a recorded status")
      end
    end

    def recorded_at_time?
      recorded_at.is_a?(::Time) || recorded_at.is_a?(::ActiveSupport::TimeWithZone)
    end
  end
end
