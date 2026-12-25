# frozen_string_literal: true

module Corvid
  # corvid#328: one version of a tenant's alternate-resource policy.
  #
  # This slice has one rule type, payer_of_last_resort, the federal
  # baseline: every AlternateResourceCheck::RESOURCE_TYPES entry must be
  # unavailable and current for the date of service (42 CFR 136.61).
  #
  # A policy is in force on a date of service, as of a moment, when it
  # was created by that moment, effective_on is on or before the date, and
  # expires_on is nil, on or after the date, or was recorded after that
  # moment. resolve at an as_of is stable only once every policy write
  # recorded at or before that as_of has committed. A write whose
  # statement ran before as_of but commits after it can still change the
  # answer (#1155 tracks the fix: a per-tenant advisory lock).
  #
  # A decision records version_reference, and replay uses at_version,
  # which never re-resolves. at_version returns the row recorded under that
  # tenant, key and version. It is exact only once #1146 makes recorded
  # policies immutable; until then a recorded row can still be changed, or
  # destroyed and recreated with the same key and version, and at_version
  # returns whatever row is recorded now.
  #
  # resolve and at_version read TenantContext before any database read. No
  # context raises MissingTenantContextError. A context that differs from
  # the requested tenant is :indeterminate with reason
  # :tenant_context_mismatch: could not determine, never "determined no".
  #
  # expires_on may be set once, from nil to a date (retirement), and only
  # by a save. Any other instance write to expires_on or
  # expires_on_recorded_at raises ImmutablePolicyError before anything is
  # written: a save re-reads the stored row under a row lock (SELECT ...
  # FOR UPDATE) and refuses unless it is a retirement of a row whose stored
  # expires_on is nil, and update_column, update_columns, touch,
  # touch_later, increment! and decrement! (touch: names included) refuse
  # them outright. Class-level update_all is not guarded.
  # Refusing changes to other columns, and destroy, is #1146.
  #
  # The recorded moments come from the database clock (clock_timestamp()),
  # never the app clock or a caller: created_at and updated_at on create,
  # and expires_on_recorded_at, which is created_at for a policy created
  # with an expiry and the database clock at the update that sets
  # expires_on from nil otherwise. A caller value for these is ignored on
  # create and overwritten on that update; a caller value for
  # expires_on_recorded_at on any other update is refused. lock_version
  # gives optimistic locking, so two stale writers cannot both set
  # expires_on: the second raises ActiveRecord::StaleObjectError.
  #
  # Absence never verifies. No policy in force, or more than one, does
  # not resolve, and the caller must treat that as could not determine. An
  # as_of at or after the database clock at resolve is :indeterminate with
  # reason :as_of_not_before_database_clock: rows recorded at or before it
  # may still arrive, so it cannot be placed.
  class AlternateResourcePolicy < ::ActiveRecord::Base
    self.table_name = "corvid_alternate_resource_policies"

    include TenantScoped

    # Raised when a write would change or remove a recorded policy. It is
    # raised before anything is written.
    class ImmutablePolicyError < ::ActiveRecord::ActiveRecordError; end

    # Same set as corvid_ar_policies_rule_type_check.
    RULE_TYPES = %w[payer_of_last_resort].freeze

    # Written only by create and retirement, which record the database clock.
    EXPIRY_COLUMNS = %w[expires_on expires_on_recorded_at].freeze

    # The database's own clock. Unlike now(), it advances inside a
    # transaction, so it is the moment of the statement that reads it.
    DATABASE_CLOCK_SQL = "SELECT clock_timestamp()"

    # The exact policy version a decision used. at_version takes it back.
    VersionReference = Data.define(:tenant_identifier, :policy_key, :version)

    # status is :resolved, :none_in_force, :ambiguous, :indeterminate or
    # :not_recorded. policy is the record only when status is :resolved.
    # reason is nil except with :indeterminate, where it is
    # :tenant_context_mismatch when the TenantContext differs from the
    # requested tenant, or :as_of_not_before_database_clock when as_of is
    # at or after the database clock.
    Resolution = Data.define(:status, :policy, :reason) do
      def initialize(status:, policy: nil, reason: nil)
        super
      end

      def resolved?
        status == :resolved && !policy.nil?
      end

      # The version the decision used, or nil when it did not resolve.
      def version_reference
        return nil unless resolved?

        VersionReference.new(
          tenant_identifier: policy.tenant_identifier,
          policy_key: policy.policy_key,
          version: policy.version
        )
      end
    end

    validates :policy_key, presence: true
    validates :version, numericality: { only_integer: true, greater_than: 0 }
    validates :rule_type, inclusion: { in: RULE_TYPES }
    validates :effective_on, presence: true
    validate :expires_on_not_before_effective_on

    before_create :record_moments_at_creation
    before_update :guard_expiry_columns

    # The one policy of tenant_identifier in force for date_of_service, as
    # recorded by as_of. The tenant filter is explicit and is applied on
    # top of the TenantScoped default scope, so another tenant's policy
    # never resolves, whatever the current TenantContext. A TenantContext
    # that differs from tenant_identifier is :indeterminate with reason
    # :tenant_context_mismatch, checked before any read; no context raises
    # MissingTenantContextError.
    #
    # An as_of at or after the database clock read here is :indeterminate
    # with reason :as_of_not_before_database_clock, whatever is in force: a
    # policy or expiry recorded at or before that as_of may still be
    # written, so no answer for it is final.
    #
    # An earlier as_of is stable only once every policy write recorded at
    # or before it has committed. A write whose statement ran before as_of
    # but commits after it can still change the answer (#1155). Replay a
    # decision with at_version, not by resolving again.
    def self.resolve(tenant_identifier:, date_of_service:, as_of:)
      require_present_string!(tenant_identifier, "tenant_identifier")
      raise ArgumentError, "date_of_service must be a Date" unless date_of_service.instance_of?(::Date)
      unless as_of.is_a?(::Time) || as_of.is_a?(ActiveSupport::TimeWithZone)
        raise ArgumentError, "as_of must be a Time"
      end

      mismatch = tenant_context_mismatch(tenant_identifier)
      return mismatch if mismatch

      database_now = database_clock
      unless as_of < database_now
        return Resolution.new(status: :indeterminate, policy: nil, reason: :as_of_not_before_database_clock)
      end

      candidates = in_force(tenant_identifier, date_of_service, as_of).order(:id).limit(2).to_a
      case candidates.size
      when 0 then Resolution.new(status: :none_in_force, policy: nil)
      when 1 then Resolution.new(status: :resolved, policy: candidates.first)
      else Resolution.new(status: :ambiguous, policy: nil)
      end
    end

    # The row recorded under this tenant, key and version, for replaying a
    # decision from its version_reference. It never re-resolves:
    # effective_on, expires_on and when the row was recorded are not
    # consulted. It is exact only once #1146 makes recorded policies
    # immutable; until then a recorded row can still be changed, or
    # destroyed and recreated with the same key and version, and this
    # returns whatever row is recorded now.
    #
    # A TenantContext that differs from tenant_identifier is :indeterminate
    # with reason :tenant_context_mismatch (could not determine, never
    # "determined no"), checked before any read, so unscoped cannot bypass
    # it; no context raises MissingTenantContextError. The TenantScoped
    # default scope stays on as well.
    #
    # The read bypasses the query cache, so a cached result never answers
    # a replay. No row is :not_recorded. More than one row cannot happen
    # under the unique index, but if it did the version would not name one
    # policy, so it is :not_recorded too rather than picking one.
    def self.at_version(tenant_identifier:, policy_key:, version:)
      require_present_string!(tenant_identifier, "tenant_identifier")
      require_present_string!(policy_key, "policy_key")
      unless version.instance_of?(::Integer) && version.positive?
        raise ArgumentError, "version must be an Integer greater than zero"
      end

      mismatch = tenant_context_mismatch(tenant_identifier)
      return mismatch if mismatch

      rows = uncached do
        where(tenant_identifier: tenant_identifier, policy_key: policy_key, version: version).limit(2).to_a
      end
      return Resolution.new(status: :resolved, policy: rows.first) if rows.size == 1

      Resolution.new(status: :not_recorded, policy: nil)
    end

    # The database clock (clock_timestamp()) as a Time. It bypasses the
    # query cache, which would otherwise return an earlier reading within
    # one request or job. Raises rather than returning nil, so a failed
    # read never places an as_of or records a moment.
    def self.database_clock
      value = with_connection do |connection|
        connection.uncached { connection.select_value(DATABASE_CLOCK_SQL) }
      end
      value = ActiveRecord::Type::DateTime.new(precision: 6).cast(value) if value.is_a?(::String)
      raise ActiveRecord::ActiveRecordError, "could not read the database clock" unless value.is_a?(::Time)

      value
    end

    def self.in_force(tenant_identifier, date_of_service, as_of)
      where(tenant_identifier: tenant_identifier)
        .where(effective_on: ..date_of_service)
        .where(created_at: ..as_of)
        .where("expires_on IS NULL OR expires_on >= ? OR expires_on_recorded_at > ?", date_of_service, as_of)
    end
    private_class_method :in_force

    # Reads TenantContext directly, not through the default scope, so an
    # unscoped block cannot bypass it. No context raises; a context other
    # than tenant_identifier returns an :indeterminate Resolution; a match
    # returns nil.
    def self.tenant_context_mismatch(tenant_identifier)
      current = Corvid::TenantContext.current_tenant_identifier
      if current.blank?
        raise Corvid::MissingTenantContextError, "current_tenant_identifier not set for #{name}"
      end
      return nil if current == tenant_identifier

      Resolution.new(status: :indeterminate, policy: nil, reason: :tenant_context_mismatch)
    end
    private_class_method :tenant_context_mismatch

    def self.require_present_string!(value, name)
      return if value.is_a?(::String) && !value.strip.empty?

      raise ArgumentError, "#{name} must be present"
    end
    private_class_method :require_present_string!

    # update_columns, touch, touch_later, increment! and decrement! skip
    # callbacks, so they cannot record the database clock at retirement:
    # any write to an expiry column, named directly or through touch:, is
    # refused before anything is written.
    def update_columns(attributes)
      refuse_expiry_write!(attributes.keys, attributes[:touch] || attributes["touch"])
      super
    end

    def touch(*names, time: nil)
      refuse_expiry_write!(names)
      super
    end

    def touch_later(*names)
      refuse_expiry_write!(names)
      super
    end

    def increment!(attribute, by = 1, touch: nil)
      refuse_expiry_write!([ attribute ], touch)
      super
    end

    def decrement!(attribute, by = 1, touch: nil)
      refuse_expiry_write!([ attribute ], touch)
      super
    end

    private

    def refuse_expiry_write!(names, touch = nil)
      names = names.map { |name| self.class.attribute_aliases.fetch(name.to_s, name.to_s) }
      if touch
        touch_names = touch == true ? [] : Array.wrap(touch).dup
        options = touch_names.extract_options!
        names |= self.class.touch_attributes_with_time(*touch_names, **options).keys.map(&:to_s)
      end
      return unless names.intersect?(EXPIRY_COLUMNS)

      raise ImmutablePolicyError, "a policy's expiry is written only by create or retirement"
    end

    def locking_column_name
      self.class.locking_enabled? ? self.class.locking_column : nil
    end

    def expires_on_not_before_effective_on
      return if expires_on.nil? || effective_on.nil?
      return if expires_on >= effective_on

      errors.add(:expires_on, "must be on or after effective_on")
    end

    # created_at, updated_at and expires_on_recorded_at come from one
    # database clock reading taken at save, whatever the caller or the app
    # clock says, so the row and an expiry given at creation are recorded
    # at the same moment.
    def record_moments_at_creation
      now = self.class.database_clock
      self.created_at = now
      self.updated_at = now
      self.expires_on_recorded_at = expires_on.nil? ? nil : now
    end

    # Runs even when validation is skipped. The only update that may write
    # an expiry column is retirement, expires_on set to a date on a row
    # whose stored expires_on is still nil; the in-memory snapshot is not
    # trusted, the stored value is re-read under a row lock. Retirement
    # records the database clock over any caller value.
    def guard_expiry_columns
      return unless expires_on_changed? || expires_on_recorded_at_changed?

      confirm_expires_on_unset_in_database!
      unless expires_on_changed? && !expires_on.nil?
        raise ImmutablePolicyError, "a policy's expires_on_recorded_at is written only by create or retirement"
      end

      now = self.class.database_clock
      self.expires_on_recorded_at = now
      self.updated_at = now
    end

    # Locks the stored row for the rest of the save's transaction and
    # refuses unless exactly one row is found with expires_on nil, so an
    # expiry set by another writer is never overwritten. A writer whose
    # lock_version is behind the stored one is an ordinary stale writer and
    # gets ActiveRecord::StaleObjectError, as optimistic locking would give
    # it; any other case is ImmutablePolicyError.
    def confirm_expires_on_unset_in_database!
      column = locking_column_name
      rows = self.class.uncached do
        self.class.unscoped.where(self.class.primary_key => id_in_database).lock
          .pluck(:expires_on, *[ column ].compact)
      end
      stored_expires_on, stored_lock_version = rows.first if rows.size == 1
      return if rows.size == 1 && stored_expires_on.nil?

      if rows.size == 1 && column && stored_lock_version != attribute_in_database(column)
        raise ActiveRecord::StaleObjectError.new(self, "update")
      end

      raise ImmutablePolicyError, "a recorded policy's expiry is already set or could not be confirmed"
    end
  end
end
