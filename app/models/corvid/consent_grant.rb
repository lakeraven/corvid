# frozen_string_literal: true

module Corvid
  # One recorded consent by a person for the grantor tenant (the row's
  # tenant_identifier) to share with one grantee tenant for one purpose,
  # from granted_at until expires_at. Nothing here shares data:
  # Corvid::ConsentCheck reads these rows to answer yes or no.
  #
  # Corvid::ConsentCheck is the only access gate. It reads the stored row
  # every time. An instance of this class, and revoked? on it, is
  # informational only: it can lag the database (for example across a
  # transaction rollback), and no caller may decide access from an
  # in-memory grant.
  #
  # Every grant has an end. expires_at is required and must follow
  # granted_at, so there is no open-ended consent.
  #
  # The grantor records its own grants: on create, tenant_identifier must
  # be the ambient tenant (Corvid::TenantContext), so a grantee or a third
  # tenant cannot record a grant owned by someone else.
  #
  # Append-only. The row is never edited or deleted. The one change it ever
  # takes is its single revocation through revoke!, which sets revoked_at
  # and revoked_by_identifier together from nil. A revoked grant stays
  # revoked: it cannot be cleared, moved to another time, or revoked again.
  # A change of consent after revocation is a new grant. The instance
  # writes that skip callbacks (update_column, update_columns, delete,
  # increment!, decrement!, toggle!, touch) raise ReadOnlyRecord. The
  # database holds the revocation pair's shape but not immutability; class
  # level writes (insert_all, update_all, delete_all) are not blocked here.
  #
  # Inputs fail closed. Identifiers must pass ConsentGrant.identifier?: a
  # String in a valid encoding, with no leading or trailing whitespace of
  # any kind, and no control, format (zero-width, byte-order mark, bidi
  # override, soft hyphen, word joiner, tag characters), line or paragraph
  # separator, private-use or unassigned character anywhere in it. Inner
  # spaces are allowed. A number, a symbol, a padded value or one carrying
  # an invisible character is refused rather than coerced, because a
  # near-match identifier is a different person or tenant. granted_at and expires_at take a Time, a TimeWithZone, a
  # DateTime, or an ISO-8601 timestamp with an explicit zone; a Date, a
  # zone-less or locale string, or any other value is a validation error
  # rather than stored as a guess about when consent began or ends.
  #
  # The id, created_at and updated_at are the server's. A caller-supplied
  # value is refused on create, because the check orders grants against
  # revocations by created_at, then id: a future-dated row would escape a
  # revocation of its sibling. The create rules hold even for save(validate: false): a
  # before_save on a new record re-runs them and aborts, so nothing is
  # inserted (save returns false, save! raises RecordNotSaved).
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
    # and the line and paragraph separators (Zl, Zp). [[:graph:]] alone
    # admits format and private-use characters, so they are named here.
    IDENTIFIER_FORBIDDEN = /[\p{C}\p{Zl}\p{Zp}]/

    # The one identifier rule, shared with Corvid::ConsentCheck. Never
    # raises: a value the pattern cannot be matched against is refused.
    def self.identifier?(value)
      value.instance_of?(::String) && value.valid_encoding? &&
        IDENTIFIER_FORMAT.match?(value) && !IDENTIFIER_FORBIDDEN.match?(value)
    rescue EncodingError, ArgumentError
      false
    end

    IDENTIFIER_MESSAGE = "must be a non-blank String with no padding, control or invisible characters"

    # Raised by revoke! on a grant that is already revoked. A second
    # revocation would overwrite who revoked and when, so it is refused.
    class AlreadyRevokedError < StandardError; end

    # Raised by revoke! on a grant that is not a stored row (never saved, or
    # destroyed). Revoking it would insert a grant born revoked, so it is
    # refused before any write.
    class NotPersistedError < StandardError; end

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

    # The two columns revoke! sets, and the timestamp that moves with them.
    REVOCATION_ATTRIBUTES = %w[revoked_at revoked_by_identifier].freeze
    REVOCATION_CHANGE = (REVOCATION_ATTRIBUTES + %w[updated_at]).freeze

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

    # A rollback after revoke! re-reads the revocation from the database
    # (see rolledback! below), so the instance matches the stored row again:
    # unrevoked when the rollback undid the revocation, revoked when it did
    # not.
    after_commit do
      @revocation_uncommitted = false
      @revocation_reread_failed = false
    end

    # Only the single revocation made by revoke! may change a saved row.
    before_update { throw(:abort) unless revocation_in_progress? }
    before_destroy { throw(:abort) }

    # Revokes the grant now, on behalf of `by`. The time is always the
    # server's clock; a caller cannot choose it, so a revocation cannot be
    # backdated to undo uses already made, or postdated to keep a grant
    # alive. The row is locked and re-read first, so two concurrent revokes
    # cannot both succeed or overwrite each other: the second sees the first
    # one's revoked_at and raises AlreadyRevokedError.
    #
    # Fails toward revoking: the save skips record validation, so a stored
    # row that fails some unrelated rule today (a padded recorded_by, a
    # purpose since removed) can still be revoked. The before_update guard
    # still allows only the nil-to-set revocation pair. If the save or its
    # commit raises, the in-memory revocation is undone, so revoked? does
    # not report true for a row that is still active. If any transaction or
    # savepoint holding this record rolls back after revoke! returned, the
    # instance re-reads its revocation columns from the stored row (see
    # rolledback!): when the rollback undid the revocation the instance is
    # unrevoked and revoke! can be called again; when it did not (a savepoint
    # around a later refused save! or destroy) the instance stays revoked.
    #
    # If that re-read fails while a transaction is still open, the error
    # (ActiveRecord::StatementInvalid for a database failure) is raised out
    # of the rollback, past the caller's rescue of the inner error, and out
    # of the enclosing transaction block. On PostgreSQL the failed read has
    # aborted the enclosing transaction, so its revocation cannot commit; the
    # raise is how the caller learns that. A rescue that drops it loses the
    # revocation.
    #
    # After that re-read the revocation columns and updated_at hold the
    # stored values, with no pending change, so a retry is not refused as an
    # unsaved edit even when the clock moved between the stored row and the
    # rolled-back save. Only those columns are reset; any other unsaved edit
    # stays and still makes revoke! refuse.
    #
    # The database row, not this instance, is the truth: ConsentCheck is the
    # only access gate, always reads the stored row, and never an in-memory
    # grant.
    #
    # Raises ArgumentError for an unacceptable `by`, NotPersistedError for a
    # grant that is not a stored row, and AlreadyRevokedError for a stored
    # revocation, each before any write.
    def revoke!(by:)
      raise ArgumentError, "by must be a non-blank String" unless self.class.identifier?(by)
      raise NotPersistedError, "only a stored consent grant can be revoked" unless persisted?

      assigned = false
      with_lock do
        raise AlreadyRevokedError, "consent grant #{id} is already revoked" if revoked?

        self.revoked_at = Time.current
        self.revoked_by_identifier = by
        assigned = true
        @revocation_uncommitted = true
        save_revocation!
      end
      self
    rescue StandardError
      if assigned
        @revocation_uncommitted = false
        forget_revocation
      end
      raise
    end

    # Rails calls this when a transaction holding this record rolls back. It
    # runs the after_rollback callbacks first and then restores dirty
    # tracking only when the record's transaction level is at most one; a
    # refused save! inside the rolled-back savepoint raises that level, so
    # the restore is skipped. Dirty marks therefore cannot tell whether the
    # rollback undid a revocation, and a restore would overwrite an undo made
    # in an after_rollback callback. So after super, a pending revocation is
    # re-read from the database (see sync_revocation_from_database).
    #
    # Rails does not swallow an error raised here: the transaction it rolls
    # back raises it in place of the error that caused the rollback, so a
    # re-read that fails while a transaction is still open reaches the caller.
    def rolledback!(**)
      super
    ensure
      sync_revocation_from_database
    end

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
    # the stored row; Corvid::ConsentCheck is the only access gate, and no
    # caller may decide access from revoked? or any in-memory grant.
    def revoked?
      !revoked_at.nil? || !revoked_by_identifier.nil?
    end

    private

    def refuse_write(method)
      raise ::ActiveRecord::ReadOnlyRecord, "#{self.class.name} is append-only; #{method} is not allowed"
    end

    def save_revocation!
      @revoking = true
      save!(validate: false)
    ensure
      @revoking = false
    end

    # Puts the revocation columns back to their stored (nil) values after
    # revoke! itself raised. revoke! saw both nil under the row lock before
    # setting them, and the save did not complete, so anything left set is
    # the failed attempt, not a stored revocation. Used only on that path.
    def forget_revocation
      restore_attributes(REVOCATION_CHANGE)
      REVOCATION_ATTRIBUTES.each { |attr| write_attribute(attr, nil) } if revoked?
    end

    # Runs only for a revocation this instance saved and has not yet seen
    # committed. Reads revoked_at, revoked_by_identifier and updated_at from
    # the stored row, as this connection now sees it, and makes the instance
    # hold exactly those values with no pending change. Every other column,
    # and any unsaved edit to it, is left alone, so revoke! still refuses
    # such an edit.
    #
    # If the stored row shows no revocation, the rollback undid it and the
    # flag is cleared. If it shows one, the flag stays while a transaction is
    # still open on the connection (its commit or rollback settles it) and is
    # cleared otherwise.
    #
    # If the re-read raises while a transaction is still open on the
    # connection (or that cannot be told), the error is raised. A swallowed
    # failure would be silent loss: PostgreSQL aborts the enclosing
    # transaction on the failed read, so its COMMIT becomes a ROLLBACK and
    # the revocation is gone with nobody told. The instance is left as it is
    # and the flag stays set. The failure is remembered, so the repeat call
    # Rails makes for every record while that error propagates (and any
    # rollback before the outermost one) neither queries the aborted
    # transaction nor raises again over it; the next rollback with no
    # transaction open re-reads.
    #
    # Only with no transaction open, after a full rollback, is a failed
    # re-read swallowed: nothing is pending, the instance is left as it is,
    # so it stays revoked (fail closed; ConsentCheck reads the stored row),
    # and the flag stays set so a later rollback re-reads again. A re-read
    # that finds no row is treated the same way, whether or not a
    # transaction is open.
    def sync_revocation_from_database
      return unless @revocation_uncommitted
      return if @revocation_reread_failed && transaction_may_be_open?

      @revocation_reread_failed = false
      stored = stored_revocation_change
      return if stored.nil?

      REVOCATION_CHANGE.each_with_index { |attr, i| write_attribute(attr, stored[i]) }
      clear_attribute_changes(REVOCATION_CHANGE)
      @revocation_uncommitted = revoked? && self.class.with_connection(&:transaction_open?)
    rescue StandardError
      raise if (@revocation_reread_failed = transaction_may_be_open?)
    end

    # Whether a transaction may still be open on this class's connection.
    # True when the check itself fails, so an uncertain answer raises rather
    # than swallows.
    def transaction_may_be_open?
      self.class.with_connection(&:transaction_open?)
    rescue StandardError
      true
    end

    # REVOCATION_CHANGE's stored values, or nil when the row is not found.
    # Bypasses the ambient tenant's default scope and names this record's id
    # and stored tenant explicitly, so the read is the same with no tenant
    # context or another tenant's; bypasses the query cache so the values
    # are the database's now, not ones cached before the rollback.
    def stored_revocation_change
      self.class.uncached do
        self.class.unscoped
            .where(id: id, tenant_identifier: attribute_in_database("tenant_identifier"))
            .pick(*REVOCATION_CHANGE)
      end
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

    # True only inside revoke!, and only when the pending change is exactly
    # the nil-to-set revocation pair (plus updated_at). Anything else,
    # including an edit made alongside the revocation, aborts.
    def revocation_in_progress?
      return false unless @revoking
      return false unless (changed - REVOCATION_CHANGE).empty?
      return false unless REVOCATION_ATTRIBUTES.all? { |attr| attribute_changed?(attr) }

      REVOCATION_ATTRIBUTES.all? do |attr|
        attribute_in_database(attr).nil? && !public_send(attr).nil?
      end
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

    # A grant is recorded unrevoked; revocation is a later act through
    # revoke!, with its own time and revoker.
    def not_revoked_on_create
      errors.add(:revoked_at, "must be blank when recording a grant") unless revoked_at_before_type_cast.nil?
      return if revoked_by_identifier_before_type_cast.nil?

      errors.add(:revoked_by_identifier, "must be blank when recording a grant")
    end
  end
end
