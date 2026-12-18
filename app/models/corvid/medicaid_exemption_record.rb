# frozen_string_literal: true

module Corvid
  # corvid#420: a Medicaid Indian exemption status stated by staff from
  # documentary evidence. Rows are append-only. The current status is the
  # latest recorded_at, and the higher id when those times tie.
  #
  # On a persisted row, the instance paths save, update, update_column,
  # update_columns, touch, destroy, and delete are refused. Relation-level
  # bulk SQL and counter updates (update_all, delete_all, insert_all,
  # update_counters / increment!) are outside the model's guard, as for
  # the repo's other append-only models.
  #
  # A new row must carry the current tenant, including under
  # save(validate: false). A missing tenant, an unset context, or a
  # different tenant refuses the insert. Relation-level bulk SQL
  # (insert_all, upsert_all) remains outside that guard.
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

    # The only string form accepted for recorded_at. Same expression as
    # Corvid::ReferralContactAttempt::ZONED_ISO_TIME; duplicated so that
    # model's behaviour stays unchanged. Date, T, time with optional
    # fractional seconds, then Z or an explicit offset. A bare date or a
    # zone-less time would be read in the server's zone, a guess about
    # when the status was recorded; locale forms are ambiguous; and
    # "infinity" casts to a Float that is not a moment at all.
    ZONED_ISO_TIME = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})
      T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?
      (?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/x

    # Non-string values recorded_at may be assigned. Same set as
    # Corvid::ReferralContactAttempt::TIME_TYPES. A Date is refused: it
    # carries no time of day, so midnight in some zone would be a guess.
    TIME_TYPES = [ ::Time, ::ActiveSupport::TimeWithZone, ::DateTime ].freeze

    # An evidence_token cites a vault document, so it holds at least one ASCII
    # letter or digit. Whitespace, invisible format characters (U+200B,
    # U+FEFF, U+00AD) and punctuation alone cite nothing. Same rule as the
    # corvid_medicaid_exemption_records_evidence_token_check constraint.
    EVIDENCE_TOKEN_FORMAT = /[A-Za-z0-9]/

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
    validates :evidence_token, format: { with: EVIDENCE_TOKEN_FORMAT, message: "must contain a letter or digit" },
                               allow_blank: true
    validate :recorded_at_zoned_time
    validate :recorded_at_in_plausible_range
    validate :tenant_identifier_matches_current_context, if: :new_record?

    before_validation :strip_person_identifier
    before_create :refuse_cross_tenant_create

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
      # Identifiers are stringified and stripped of leading and trailing
      # Unicode whitespace before the query. The hash is keyed by the stored
      # string, so a symbol or a padded value finds the same row as its text.
      def current_for(person_identifiers)
        identifiers = normalized_person_identifiers(person_identifiers)
        return {} if identifiers.empty?

        current_rows(identifiers).index_by(&:person_identifier)
      end

      private

      # Same edge-strip as strip_person_identifier, so a lookup finds the
      # value a write stored. String#strip leaves NBSP and ideographic space.
      def normalized_person_identifier(person_identifier)
        UnicodeWhitespace.strip_edges(person_identifier.to_s)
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

    def tenant_identifier_matches_current_context
      return if tenant_matches_current_context?

      errors.add(:tenant_identifier, "must equal the current tenant")
    end

    # save(validate: false) skips validations. The insert still stops when the
    # tenant is missing, the context is unset, or they differ. Bulk SQL
    # (insert_all, upsert_all) never runs this callback.
    def refuse_cross_tenant_create
      return if tenant_matches_current_context?

      unless errors.added?(:tenant_identifier, "must equal the current tenant")
        errors.add(:tenant_identifier, "must equal the current tenant")
      end
      throw :abort
    end

    # Nil on either side is not a match.
    def tenant_matches_current_context?
      current = Corvid::TenantContext.current_tenant_identifier
      !tenant_identifier.nil? && !current.nil? && tenant_identifier == current
    end

    # Strings only. Leading and trailing Unicode whitespace is removed, the
    # same set as String#blank? and the person_identifier CHECK. A blank
    # required identifier stays blank so presence validation refuses it.
    # String#strip is not used: it leaves NBSP and ideographic space.
    def strip_person_identifier
      value = person_identifier
      return unless value.is_a?(String)

      self.person_identifier = UnicodeWhitespace.strip_edges(value)
    end

    # nil is left to the presence check. A String must be a zoned ISO-8601
    # timestamp with a valid civil date; any other raw value must already be
    # a time. Anything else (a Date, an Integer, a locale or zone-less
    # string) would be cast by guessing, or pass through and fail later.
    def recorded_at_zoned_time
      raw = recorded_at_before_type_cast
      return if raw.nil?
      return if zoned_recorded_at?(raw)

      errors.add(:recorded_at, "is not a valid time")
    end

    def zoned_recorded_at?(raw)
      if raw.is_a?(::String)
        zoned_iso_time?(raw) && recorded_at_time?
      else
        TIME_TYPES.any? { |type| raw.is_a?(type) } && recorded_at_time?
      end
    end

    # The cast rolls an impossible date (30 February) forward to a real
    # one, so the calendar date is checked before the cast is trusted.
    def zoned_iso_time?(raw)
      match = ZONED_ISO_TIME.match(raw)
      !match.nil? && ::Date.valid_civil?(match[:year].to_i, match[:month].to_i, match[:day].to_i)
    end

    def recorded_at_time?
      recorded_at.is_a?(::Time) || recorded_at.is_a?(::ActiveSupport::TimeWithZone)
    end

    # A cast value that is not a time (a Float infinity from "infinity" or
    # "-infinity") cannot be placed in range, so it is refused here rather
    # than let through unchecked.
    def recorded_at_in_plausible_range
      return if recorded_at.nil?

      unless recorded_at_time?
        errors.add(:recorded_at, "is not a valid time") unless errors.added?(:recorded_at, "is not a valid time")
        return
      end

      if recorded_at > Time.current + FUTURE_TOLERANCE
        errors.add(:recorded_at, "is more than 5 minutes ahead of now")
      elsif recorded_at < RECORDED_AT_FLOOR
        errors.add(:recorded_at, "is too early to be a recorded status")
      end
    end
  end
end
