# frozen_string_literal: true

module Corvid
  # One recorded consent by a person for the grantor tenant (the row's
  # tenant_identifier) to share with one grantee tenant for one purpose,
  # from granted_at until expires_at. Nothing here shares data, and
  # nothing reads these rows yet: the consent check that answers yes or no
  # is a later slice of #336.
  #
  # An instance, and revoked? on it, is informational only; no caller may
  # decide access from an in-memory grant.
  #
  # Every grant has an end. expires_at is required and must follow
  # granted_at, so there is no open-ended consent.
  #
  # The grantor records its own grants: on create, tenant_identifier must
  # be the ambient tenant (Corvid::TenantContext), so a grantee or a third
  # tenant cannot record a grant owned by someone else.
  #
  # Append-only. The row is never edited or deleted, and it is recorded
  # unrevoked. The revocation columns exist for a later slice of #336; no
  # save sets them here. The instance writes that skip callbacks
  # (update_column, update_columns, delete, increment!, decrement!,
  # toggle!, touch) raise ReadOnlyRecord. The database holds the
  # revocation pair's shape but not immutability; class level writes
  # (insert_all, update_all, delete_all) are not blocked here.
  #
  # Inputs fail closed. Identifiers must pass ConsentGrant.identifier?: a
  # String in a valid encoding, with no leading or trailing whitespace of
  # any kind, and no control, format (zero-width, byte-order mark, bidi
  # override, soft hyphen, word joiner, tag characters), default-ignorable
  # (Hangul fillers, variation selectors, combining grapheme joiner,
  # Mongolian free variation selectors), line or paragraph separator,
  # private-use or unassigned character anywhere in it. Inner
  # spaces are allowed. A number, a symbol, a padded value or one carrying
  # an invisible character is refused rather than coerced, because a
  # near-match identifier is a different person or tenant. granted_at and
  # expires_at take a Time, a TimeWithZone, a DateTime, or an ISO-8601
  # timestamp with an explicit zone; a Date, a zone-less or locale string,
  # or any other value is a validation error rather than stored as a guess
  # about when consent began or ends.
  #
  # The id, created_at and updated_at are the server's. A caller-supplied
  # value is refused on create, because revocations are to be ordered
  # against grants by created_at, then id: a future-dated row would escape
  # a revocation of its sibling. The create rules hold even for
  # save(validate: false): a before_save on a new record re-runs them and
  # aborts, so nothing is inserted (save returns false, save! raises
  # RecordNotSaved).
  class ConsentGrant < ::ActiveRecord::Base
    self.table_name = "corvid_consent_grants"

    include TenantScoped

    # Same set as corvid_consent_grants_purpose_check.
    PURPOSES = %w[coordinated_entry medical_care benefits_assistance].freeze

    # An identifier starts and ends with a visible character. [[:graph:]]
    # excludes Unicode spaces such as U+00A0 and U+2003, so they cannot pad
    # either end.
    IDENTIFIER_FORMAT = /\A[[:graph:]](?:.*[[:graph:]])?\z/m

    # Refused anywhere in an identifier: every "other" character (Cc
    # control, including U+0085; Cf format, such as U+200B, U+FEFF, U+202E,
    # U+00AD, U+2060 and tag characters; Cs; Co private use; Cn unassigned)
    # and the line and paragraph separators (Zl, Zp), plus every
    # default-ignorable code point (such as U+3164 and U+115F Hangul
    # fillers, U+FE0F variation selector, U+034F combining grapheme joiner,
    # U+180B Mongolian free variation selector): these render as nothing,
    # and many are letters or marks, not C. [[:graph:]] alone admits format,
    # private-use and default-ignorable characters, so they are named here.
    IDENTIFIER_FORBIDDEN = /[\p{C}\p{Zl}\p{Zp}\p{Default_Ignorable_Code_Point}]/

    # The one identifier rule, for the later consent check too. Never
    # raises: a value the pattern cannot be matched against is refused.
    def self.identifier?(value)
      value.instance_of?(::String) && value.valid_encoding? &&
        IDENTIFIER_FORMAT.match?(value) && !IDENTIFIER_FORBIDDEN.match?(value)
    rescue EncodingError, ArgumentError
      false
    end

    IDENTIFIER_MESSAGE = "must be a non-blank String with no padding, control or invisible characters"

    # The only string form accepted for granted_at and expires_at: date, T,
    # time with optional fractional seconds, then Z or an explicit offset.
    # A bare date or a zone-less time would be read in the server's zone, a
    # guess about when consent began or ends. The time fields and the offset
    # are range-checked here because the cast does not refuse them.
    ZONED_ISO_TIME = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})
      T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?
      (?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/x

    # Non-string values granted_at and expires_at may be assigned. A Date is
    # refused: it carries no time of day.
    TIME_TYPES = [ ::Time, ::ActiveSupport::TimeWithZone, ::DateTime ].freeze

    # The person token stays out of inspect. Kept narrow on purpose.
    FILTERED_ATTRIBUTES = %w[person_identifier].freeze
    self.filter_attributes |= FILTERED_ATTRIBUTES

    # Set by the server when the row is inserted, never by the caller.
    TIMESTAMP_ATTRIBUTES = %w[created_at updated_at].freeze

    # TenantScoped's presence check calls blank?, which raises on a String
    # in an invalid encoding. Refuse such a tenant before validation runs, so
    # save answers false instead of raising.
    before_validation :refuse_unreadable_tenant_identifier

    validates :purpose, inclusion: { in: PURPOSES }
    validate :purpose_is_a_string
    validate :identifiers_are_acceptable
    validate :grantor_is_ambient_tenant, on: :create
    validate :grantee_is_not_grantor
    validate :granted_at_and_expires_at_are_times
    validate :expires_after_granted
    validate :not_revoked_on_create, on: :create
    validate :timestamps_not_supplied, on: :create
    validate :id_not_supplied, on: :create

    # The create rules again, for a save that skipped validation. A before
    # save runs before Rails fills the timestamps, so a caller's created_at
    # is still told apart from the server's.
    before_save :refuse_invalid_create, if: :new_record?
    before_create :remember_server_timestamps

    # A saved row never changes.
    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    # Instance writes that skip callbacks and validation. Refused outright,
    # before any query, so they cannot edit, delete or re-time a grant.
    def update_column(*)
      refuse_write(:update_column)
    end

    def update_columns(*)
      refuse_write(:update_columns)
    end

    def delete
      refuse_write(:delete)
    end

    def increment!(*, **)
      refuse_write(:increment!)
    end

    def decrement!(*, **)
      refuse_write(:decrement!)
    end

    def toggle!(*)
      refuse_write(:toggle!)
    end

    def touch(*, **)
      refuse_write(:touch)
    end

    # Either column set means revoked: a row with only one of them (which
    # the database refuses) is still never treated as active.
    #
    # Informational only. It reports this instance, which can differ from
    # the stored row; no caller may decide access from revoked? or any
    # in-memory grant.
    def revoked?
      !revoked_at.nil? || !revoked_by_identifier.nil?
    end

    private

    def refuse_write(method)
      raise ::ActiveRecord::ReadOnlyRecord, "#{self.class.name} is append-only; #{method} is not allowed"
    end

    # Aborts the insert when the record breaks a create rule. Reached with
    # validation already passed on an ordinary save, so it only refuses what
    # save(validate: false) let through.
    def refuse_invalid_create
      throw(:abort) unless valid?(:create)
    end

    # The values Rails has just written, so a create that an enclosing
    # transaction rolled back can be saved again: those are the server's
    # timestamps, not the caller's.
    def remember_server_timestamps
      @server_timestamps = TIMESTAMP_ATTRIBUTES.to_h { |attr| [ attr, read_attribute_before_type_cast(attr) ] }
    end

    def timestamps_not_supplied
      TIMESTAMP_ATTRIBUTES.each do |attr|
        raw = read_attribute_before_type_cast(attr)
        next if raw.nil?
        next if !@server_timestamps.nil? && @server_timestamps[attr].equal?(raw)

        errors.add(attr, "is set by the server and cannot be supplied")
      end
    end

    # The id is the database's sequence value. A caller-supplied id could
    # place a grant at or below a revoked row's id and change how an
    # equal-time revocation covers it.
    def id_not_supplied
      errors.add(:id, "is set by the server and cannot be supplied") unless id_before_type_cast.nil?
    end

    # The value the caller passed, before the string column casts a symbol
    # into text. Inclusion alone would accept :medical_care.
    def purpose_is_a_string
      raw = purpose_before_type_cast
      return if raw.nil? || raw.instance_of?(::String)

      errors.add(:purpose, "must be a String") unless errors.added?(:purpose, "must be a String")
    end

    def identifiers_are_acceptable
      %i[person_identifier grantee_tenant_identifier recorded_by_identifier].each do |attr|
        next if self.class.identifier?(read_attribute_before_type_cast(attr))

        errors.add(attr, IDENTIFIER_MESSAGE)
      end
    end

    def refuse_unreadable_tenant_identifier
      raw = read_attribute_before_type_cast(:tenant_identifier)
      return unless raw.is_a?(::String) && !raw.valid_encoding?

      errors.add(:tenant_identifier, IDENTIFIER_MESSAGE)
      throw(:abort)
    end

    # The raw value, so a Symbol or padded tenant is refused rather than
    # cast, and it must be the tenant whose context is set now.
    def grantor_is_ambient_tenant
      raw = read_attribute_before_type_cast(:tenant_identifier)
      ambient = Corvid::TenantContext.current_tenant_identifier
      if !self.class.identifier?(raw)
        errors.add(:tenant_identifier, IDENTIFIER_MESSAGE)
      elsif ambient.nil? || raw != ambient
        errors.add(:tenant_identifier, "must be the current tenant")
      end
    end

    def grantee_is_not_grantor
      return if grantee_tenant_identifier.nil? || tenant_identifier.nil?
      return unless grantee_tenant_identifier == tenant_identifier

      errors.add(:grantee_tenant_identifier, "cannot be the granting tenant")
    end

    def granted_at_and_expires_at_are_times
      %i[granted_at expires_at].each do |attr|
        raw = read_attribute_before_type_cast(attr)
        if raw.nil?
          errors.add(attr, :blank)
        elsif !accepted_time?(raw, public_send(attr))
          errors.add(attr, "is not a valid time")
        end
      end
    end

    # A String must be a zoned ISO-8601 timestamp on a real calendar day
    # that cast to a time; any other raw value must already be a time. The
    # cast rolls an impossible date (30 February) forward, so the calendar
    # date is checked before the cast is trusted.
    def accepted_time?(raw, cast)
      return false unless cast.is_a?(::Time) || cast.is_a?(::ActiveSupport::TimeWithZone)

      if raw.is_a?(::String)
        match = ZONED_ISO_TIME.match(raw)
        !match.nil? && ::Date.valid_civil?(match[:year].to_i, match[:month].to_i, match[:day].to_i)
      else
        TIME_TYPES.any? { |type| raw.is_a?(type) }
      end
    end

    # Compared only once both are accepted times, so a refused value never
    # reaches the comparison.
    def expires_after_granted
      return if errors.include?(:granted_at) || errors.include?(:expires_at)
      return if expires_at > granted_at

      errors.add(:expires_at, "must be after granted_at")
    end

    # A grant is recorded unrevoked; revocation is a later act with its own
    # time and revoker.
    def not_revoked_on_create
      errors.add(:revoked_at, "must be blank when recording a grant") unless revoked_at_before_type_cast.nil?
      return if revoked_by_identifier_before_type_cast.nil?

      errors.add(:revoked_by_identifier, "must be blank when recording a grant")
    end
  end
end
