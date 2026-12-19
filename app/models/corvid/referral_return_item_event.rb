# frozen_string_literal: true

module Corvid
  # corvid#1004: one step in a return item's status history. Append-only:
  # the item's current status is its latest event by id, never an edit, and
  # update, destroy, update_columns, delete, touch, increment! and decrement!
  # are refused once a row is persisted.
  #
  # "received" needs evidence: an attached source document (a vault
  # document token, ADR 0003) and at least two distinct identifier KINDS a
  # person matched to the referral. Only the kinds are stored, never the
  # identifier values. A rejected document is not attached, so it carries a
  # reason and no token or match kinds; the other statuses carry no evidence
  # at all. The same per-event rules (distinct known kinds, token shape, an
  # opaque ASCII actor) are check constraints on the table. The database does
  # not enforce the order of events; Corvid::ReferralReturnItems refuses to
  # answer for, or append to, a trail out of order (IndeterminateTrail).
  #
  # occurred_at fails closed like ReferralContactAttempt#attempted_at: a
  # String must be a zoned ISO-8601 timestamp with a real calendar date,
  # any other raw value must already be a time, and the time must lie
  # between OCCURRED_AT_FLOOR and FUTURE_TOLERANCE past the server clock.
  #
  # facility_identifier is the item's: nil only when the item's is nil,
  # otherwise the same non-blank, stripped String.
  class ReferralReturnItemEvent < ::ActiveRecord::Base
    self.table_name = "corvid_referral_return_item_events"

    include TenantScoped

    # Same sets as the corvid_return_item_events_*_check constraints.
    STATUSES = %w[expected received accepted completed rejected].freeze
    REJECTION_REASONS = %w[wrong_patient illegible needs_resend].freeze
    IDENTIFIER_KINDS = %w[name date_of_birth medical_record_number address phone].freeze

    # Distinct identifier kinds a person must match before a document counts
    # as received.
    MINIMUM_MATCH_KINDS = 2

    # The shape of a vault document token (ADR 0003): dc_ then a ULID in
    # Crockford base32 (uppercase, no I, L, O or U) whose first character is
    # 0-7, since a ULID is 128 bits and 26 characters hold 130. Same as the
    # evidence check constraint, so a file name, free text or another kind
    # of token is refused.
    TOKEN_FORMAT = /\Adc_[0-7][0-9A-HJKMNP-TV-Z]{25}\z/

    # The shape of an actor: an opaque ASCII identifier of up to 128
    # characters starting with a letter or digit. Same as the
    # corvid_return_item_events_actor_format_check constraint, so whitespace,
    # invisible characters and free text are refused.
    ACTOR_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9_.:\-]{0,127}\z/

    # How far ahead of the server clock occurred_at may be, to allow for skew
    # between the recording device and the server.
    FUTURE_TOLERANCE = 5.minutes

    # The earliest occurred_at accepted. An earlier value is a mistyped or
    # mis-parsed date (such as a two-digit year), not a return item event.
    OCCURRED_AT_FLOOR = Time.utc(2000, 1, 1).freeze

    # The only string form accepted for occurred_at: date, T, time with
    # optional fractional seconds, then Z or an explicit offset. A bare date
    # or a zone-less time would be read in the server's zone, a guess.
    ZONED_ISO_TIME = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})
      T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?
      (?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/x

    # Non-string values occurred_at may be assigned. A Date carries no time
    # of day, so it is refused.
    TIME_TYPES = [ ::Time, ::ActiveSupport::TimeWithZone, ::DateTime ].freeze

    # Blank includes any Unicode whitespace (U+00A0, U+3000).
    BLANK = /\A[[:space:]]*\z/

    belongs_to :referral_return_item, class_name: "Corvid::ReferralReturnItem", inverse_of: :events

    validates :status, inclusion: { in: STATUSES }
    validates :occurred_at, presence: true
    validate :actor_identifier_format
    validate :match_identifier_kinds_array
    validate :occurred_at_zoned_time
    validate :occurred_at_in_plausible_range
    validate :evidence_matches_status
    validate :item_in_same_tenant
    validate :facility_identifier_matches_item

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    def update_columns(attributes)
      refuse_if_persisted!

      super
    end

    def delete
      refuse_if_persisted!

      super
    end

    def touch(*names, time: nil)
      refuse_if_persisted!

      super
    end

    def increment!(attribute, by = 1, touch: nil)
      refuse_if_persisted!

      super
    end

    def decrement!(attribute, by = 1, touch: nil)
      refuse_if_persisted!

      super
    end

    def occurred_at_time?
      occurred_at.is_a?(::Time) || occurred_at.is_a?(::ActiveSupport::TimeWithZone)
    end

    private

    def refuse_if_persisted!
      raise ActiveRecord::ReadOnlyRecord, "#{self.class.name} rows are append-only" if persisted?
    end

    # The raw value must be a String: the cast would turn an Integer into a
    # matching one. Matching a String with invalid encoding raises, so it is
    # checked first.
    def actor_identifier_format
      raw = actor_identifier_before_type_cast
      if raw.nil?
        errors.add(:actor_identifier, :blank)
      elsif !raw.is_a?(::String) || !raw.valid_encoding? || !raw.match?(ACTOR_FORMAT)
        errors.add(:actor_identifier, "must be an opaque ASCII identifier")
      end
    end

    # nil would reach the NOT NULL column as a database error.
    def match_identifier_kinds_array
      errors.add(:match_identifier_kinds, "must be a list") unless match_identifier_kinds.is_a?(::Array)
    end

    # nil is left to the presence check.
    def occurred_at_zoned_time
      raw = occurred_at_before_type_cast
      return if raw.nil?

      valid =
        if raw.is_a?(::String)
          zoned_iso_time?(raw) && occurred_at_time?
        else
          TIME_TYPES.any? { |type| raw.is_a?(type) } && occurred_at_time?
        end
      errors.add(:occurred_at, "is not a valid time") unless valid
    end

    # The cast rolls an impossible date (30 February) forward to a real
    # one, so the calendar date is checked before the cast is trusted.
    def zoned_iso_time?(raw)
      match = ZONED_ISO_TIME.match(raw)
      !match.nil? && ::Date.valid_civil?(match[:year].to_i, match[:month].to_i, match[:day].to_i)
    end

    def occurred_at_in_plausible_range
      return if occurred_at.nil?

      unless occurred_at_time?
        errors.add(:occurred_at, "is not a valid time") unless errors.added?(:occurred_at, "is not a valid time")
        return
      end

      if occurred_at > Time.current + FUTURE_TOLERANCE
        errors.add(:occurred_at, "cannot be in the future")
      elsif occurred_at < OCCURRED_AT_FLOOR
        errors.add(:occurred_at, "is too early to be a return item event")
      end
    end

    def evidence_matches_status
      case status
      when "received" then validate_received_evidence
      when "rejected" then validate_rejected_evidence
      else validate_no_evidence
      end
    end

    def validate_received_evidence
      token = source_document_token
      if token.nil? || token.to_s.match?(BLANK)
        errors.add(:source_document_token, :blank)
      elsif !token.to_s.match?(TOKEN_FORMAT)
        errors.add(:source_document_token, "must be a vault document token")
      end
      kinds = Array(match_identifier_kinds)
      unless kinds.all? { |k| IDENTIFIER_KINDS.include?(k) } && kinds.uniq.size >= MINIMUM_MATCH_KINDS
        errors.add(:match_identifier_kinds,
                   "must name at least #{MINIMUM_MATCH_KINDS} distinct kinds from #{IDENTIFIER_KINDS.join(', ')}")
      end
      errors.add(:rejection_reason, "must be blank unless rejected") unless rejection_reason.nil?
    end

    def validate_rejected_evidence
      errors.add(:rejection_reason, :inclusion) unless REJECTION_REASONS.include?(rejection_reason)
      errors.add(:source_document_token, "must be blank: a rejected document is not attached") unless source_document_token.nil?
      return if Array(match_identifier_kinds).empty?

      errors.add(:match_identifier_kinds, "must be empty: a rejected document is not attached")
    end

    def validate_no_evidence
      errors.add(:source_document_token, "must be blank unless received") unless source_document_token.nil?
      errors.add(:match_identifier_kinds, "must be empty unless received") unless Array(match_identifier_kinds).empty?
      errors.add(:rejection_reason, "must be blank unless rejected") unless rejection_reason.nil?
    end

    def item_in_same_tenant
      return unless referral_return_item && tenant_identifier
      return if referral_return_item.tenant_identifier == tenant_identifier

      errors.add(:referral_return_item, "must belong to the same tenant")
    end

    # The raw value must be a String: the cast would turn an Integer into a
    # matching one.
    def facility_identifier_matches_item
      raw = facility_identifier_before_type_cast
      expected = referral_return_item&.facility_identifier
      return if raw.nil? && expected.nil?

      unless raw.instance_of?(::String) && !raw.strip.empty? && raw == raw.strip && raw == expected
        errors.add(:facility_identifier, "must be the return item's facility")
      end
    end
  end
end
