# frozen_string_literal: true

module Corvid
  # corvid#122: one CSC or 105(l) lease cost for a period, in integer cents.
  # Track and report only. A nil amount means the figure is unknown, never
  # zero. Rows are append-only; a correction is a new row naming the one it
  # corrects. The database requires the same tenant and cost type, and each
  # entry is corrected at most once.
  #
  # period_start and period_end accept a Date or an ISO-8601 calendar date
  # (YYYY-MM-DD). DateTime is a Date subclass and is refused, as are Time,
  # integers, and any other value. amount_cents accepts only a non-negative
  # Integer inside the bigint range, or nil.
  class IsdeaaCostEntry < Corvid::ApplicationRecord
    self.table_name = "corvid_isdeaa_cost_entries"

    include TenantScoped

    COST_TYPES = %w[csc lease_105l].freeze
    MAX_AMOUNT_CENTS = 9_223_372_036_854_775_807
    SOURCE_NOTE_MAX = 500
    # The only string form accepted for a period. Other forms, such as
    # 03/04/2026, are ambiguous, and an impossible day such as 30 February
    # must not roll forward into a real date.
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/

    belongs_to :corrects_entry, class_name: "Corvid::IsdeaaCostEntry", optional: true

    validates :cost_type, inclusion: { in: COST_TYPES }
    validates :program_identifier, presence: true, if: :csc?
    validates :facility_identifier, presence: true, if: :lease_105l?
    validates :period_start, :period_end, presence: true
    validates :source_note, presence: true, length: { maximum: SOURCE_NOTE_MAX }
    validates :recorded_by_identifier, presence: true
    validate :periods_are_calendar_dates
    validate :period_end_on_or_after_start
    validate :amount_cents_is_whole_cents
    validate :corrects_entry_matches
    validate :corrects_entry_not_already_corrected

    # Entries no other entry corrects. A corrected entry is superseded and
    # drops out of a period summary. The subquery goes through the tenant
    # default scope like the outer query, and it is filtered to non-null so
    # NOT IN never meets a NULL and silently matches nothing.
    scope :not_superseded, lambda {
      where.not(id: IsdeaaCostEntry.where.not(corrects_entry_id: nil).select(:corrects_entry_id))
    }

    before_validation :strip_source_note
    before_validation :strip_identifiers
    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    class << self
      # A Date, or a real ISO calendar date. Anything else, including
      # DateTime, is nil so callers can refuse it instead of guessing.
      def calendar_date(value)
        return value if value.instance_of?(::Date)
        return iso_calendar_date(value) if value.is_a?(::String)

        nil
      end

      private

      def iso_calendar_date(value)
        match = ISO_DATE.match(value)
        return if match.nil?

        year = match[:year].to_i
        month = match[:month].to_i
        day = match[:day].to_i
        return unless ::Date.valid_date?(year, month, day)

        ::Date.new(year, month, day)
      end
    end

    private

    def csc?
      cost_type == "csc"
    end

    def lease_105l?
      cost_type == "lease_105l"
    end

    def strip_source_note
      self.source_note = source_note.strip if source_note.is_a?(String)
    end

    def strip_identifiers
      strip_identifier(:program_identifier, blank_to_nil: true)
      strip_identifier(:facility_identifier, blank_to_nil: true)
      strip_identifier(:recorded_by_identifier, blank_to_nil: false)
    end

    # Strings only. A blank optional identifier is stored as nil; a blank
    # required identifier stays blank so presence validation refuses it.
    def strip_identifier(attribute, blank_to_nil:)
      value = public_send(attribute)
      return unless value.is_a?(String)

      stripped = value.strip
      stripped = nil if blank_to_nil && stripped.empty?
      public_send(:"#{attribute}=", stripped)
    end

    def periods_are_calendar_dates
      %i[period_start period_end].each do |attribute|
        raw = public_send(:"#{attribute}_before_type_cast")
        next if raw.nil? || self.class.calendar_date(raw)

        errors.add(attribute, "is not a valid date")
      end
    end

    def period_end_on_or_after_start
      start_on = self.class.calendar_date(period_start_before_type_cast)
      end_on = self.class.calendar_date(period_end_before_type_cast)
      return if start_on.nil? || end_on.nil? || end_on >= start_on

      errors.add(:period_end, "must be on or after period_start")
    end

    def amount_cents_is_whole_cents
      raw = amount_cents_before_type_cast
      return if raw.nil? || whole_cents?(raw)

      errors.add(:amount_cents, "must be a non-negative integer number of cents")
    end

    def whole_cents?(raw)
      raw.instance_of?(Integer) && raw.between?(0, MAX_AMOUNT_CENTS)
    end

    # Loaded through the tenant default scope, so an id from another tenant
    # resolves to nothing and gets the same error as an id that does not exist.
    def corrects_entry_matches
      return if corrects_entry_id.nil?
      return if corrects_entry_in_scope?

      errors.add(:corrects_entry, "must be an entry with the same tenant and cost type")
    end

    # Runs only once the tenant-scoped target resolved, so the error never
    # reveals whether an id from another tenant exists or has been corrected.
    # The unique index on corrects_entry_id still refuses a concurrent duplicate.
    def corrects_entry_not_already_corrected
      return unless corrects_entry_in_scope?
      return unless self.class.where(corrects_entry_id: corrects_entry_id).where.not(id: id).exists?

      errors.add(:corrects_entry, "has already been corrected")
    end

    def corrects_entry_in_scope?
      target = corrects_entry
      !target.nil? && target.tenant_identifier == tenant_identifier && target.cost_type == cost_type
    end
  end
end
