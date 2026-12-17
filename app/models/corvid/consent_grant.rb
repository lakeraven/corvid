# frozen_string_literal: true

module Corvid
  # One recorded consent by a person for the grantor tenant (the row's
  # tenant_identifier) to share with one grantee tenant for one purpose,
  # from granted_at until expires_at. Nothing here shares data:
  # Corvid::ConsentCheck reads these rows to answer yes or no.
  #
  # Every grant has an end. expires_at is required and must follow
  # granted_at, so there is no open-ended consent.
  #
  # Append-only. The row is never edited or deleted. The one change it ever
  # takes is its single revocation through revoke!, which sets revoked_at
  # and revoked_by_identifier together from nil. A revoked grant stays
  # revoked: it cannot be cleared, moved to another time, or revoked again.
  # A change of consent after revocation is a new grant.
  #
  # Inputs fail closed. Identifiers must be non-blank Strings equal to their
  # own strip; a number, a symbol or a padded value is refused rather than
  # coerced, because a near-match identifier is a different person or
  # tenant. granted_at and expires_at take a Time, a TimeWithZone, a
  # DateTime, or an ISO-8601 timestamp with an explicit zone; a Date, a
  # zone-less or locale string, or any other value is a validation error
  # rather than stored as a guess about when consent began or ends.
  class ConsentGrant < ::ActiveRecord::Base
    self.table_name = "corvid_consent_grants"

    include TenantScoped

    # Same set as corvid_consent_grants_purpose_check.
    PURPOSES = %w[coordinated_entry medical_care benefits_assistance].freeze

    # Raised by revoke! on a grant that is already revoked. A second
    # revocation would overwrite who revoked and when, so it is refused.
    class AlreadyRevokedError < StandardError; end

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

    validates :purpose, inclusion: { in: PURPOSES }
    validate :purpose_is_a_string
    validate :identifiers_are_trimmed_strings
    validate :grantee_is_not_grantor
    validate :granted_at_and_expires_at_are_times
    validate :expires_after_granted
    validate :not_revoked_on_create, on: :create

    # Only the single revocation made by revoke! may change a saved row.
    before_update { throw(:abort) unless revocation_in_progress? }
    before_destroy { throw(:abort) }

    # Revokes the grant now, on behalf of `by`. The time is always the
    # server's clock; a caller cannot choose it, so a revocation cannot be
    # backdated to undo uses already made, or postdated to keep a grant
    # alive. The row is locked and re-read first, so two concurrent revokes
    # cannot both succeed or overwrite each other: the second sees the first
    # one's revoked_at and raises AlreadyRevokedError.
    def revoke!(by:)
      unless by.instance_of?(::String) && !by.strip.empty? && by == by.strip
        raise ArgumentError, "by must be a non-blank String"
      end

      with_lock do
        raise AlreadyRevokedError, "consent grant #{id} is already revoked" if revoked?

        self.revoked_at = Time.current
        self.revoked_by_identifier = by
        @revoking = true
        begin
          save!
        ensure
          @revoking = false
        end
      end
      self
    end

    # Either column set means revoked: a row with only one of them (which
    # the database refuses) is still never treated as active.
    def revoked?
      !revoked_at.nil? || !revoked_by_identifier.nil?
    end

    private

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

    def identifiers_are_trimmed_strings
      %i[person_identifier grantee_tenant_identifier recorded_by_identifier].each do |attr|
        raw = read_attribute_before_type_cast(attr)
        next if raw.instance_of?(::String) && !raw.strip.empty? && raw == raw.strip

        errors.add(attr, "must be a non-blank String")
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
