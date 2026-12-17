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
  # moment. A decision for a past as_of therefore uses only what was
  # recorded by then: a later, backdated retirement does not change it.
  #
  # A persisted row is immutable except that expires_on may be set once,
  # from nil to a date, through save or update (retirement); a changed rule
  # is a new version. Any other change to an IMMUTABLE_ATTRIBUTES column
  # raises ImmutablePolicyError before anything is written, whatever the
  # path: save, save!, update, update!, save(validate: false),
  # update_attribute, update_column(s) (including a column named through
  # their touch: option, as a symbol, a string, an Array or an Array with
  # trailing options), touch with a column name and touch_later with a
  # column name (as a symbol, a string or an alias), which is refused
  # before the instance changes or a deferred touch is registered. A plain
  # touch or touch_later, or update_columns with touch: true (updated_at
  # only), stays allowed.
  #
  # lock_version is not a caller's to write: a persisted policy whose
  # lock_version was assigned is refused on save, and update_column(s),
  # touch, touch_later, increment!, decrement! and toggle! naming it are
  # refused, so a stale writer cannot copy the current lock_version past
  # optimistic locking.
  # As a second line of defence, retirement re-reads expires_on from the
  # database under a row lock (SELECT ... FOR UPDATE) and raises if it is
  # already set or the row cannot be read, rather than trusting the
  # in-memory snapshot. destroy, destroy! and
  # delete of a persisted policy raise too; class-level delete_all,
  # update_all and raw SQL bypass the model and are out of scope here
  # (a database trigger is follow-up work, #1084).
  #
  # The recorded moments come from the database clock (clock_timestamp()),
  # never the app clock or a caller: created_at and updated_at on create,
  # and expires_on_recorded_at, which is created_at for a policy created
  # with an expiry and the database clock at the update that sets
  # expires_on from nil otherwise. A caller value for these is ignored on
  # create and overwritten on that update. lock_version gives optimistic
  # locking, so two stale writers cannot both set expires_on: the second
  # raises ActiveRecord::StaleObjectError.
  #
  # Absence never verifies. No policy in force, or more than one, does
  # not resolve, and the caller must treat that as could not determine. An
  # as_of at or after the database clock at resolve is :indeterminate: rows
  # recorded at or before it may still arrive, so it cannot be placed.
  class AlternateResourcePolicy < ::ActiveRecord::Base
    self.table_name = "corvid_alternate_resource_policies"

    include TenantScoped

    # Raised when a write would change or remove a recorded policy. It is
    # raised before anything is written.
    class ImmutablePolicyError < ::ActiveRecord::ActiveRecordError; end

    # Same set as corvid_ar_policies_rule_type_check.
    RULE_TYPES = %w[payer_of_last_resort].freeze

    # Columns a persisted policy never changes. created_at is frozen because
    # resolve reads it as the moment the policy was recorded.
    FROZEN_ATTRIBUTES = %w[tenant_identifier policy_key version rule_type effective_on created_at].freeze
    # Columns that change only on retirement: expires_on from nil to a
    # date, with expires_on_recorded_at written by this model.
    RETIREMENT_ATTRIBUTES = %w[expires_on expires_on_recorded_at].freeze
    IMMUTABLE_ATTRIBUTES = (FROZEN_ATTRIBUTES + RETIREMENT_ATTRIBUTES).freeze

    # The database's own clock. Unlike now(), it advances inside a
    # transaction, so it is the moment of the statement that reads it.
    DATABASE_CLOCK_SQL = "SELECT clock_timestamp()"

    # status is :resolved, :none_in_force, :ambiguous or :indeterminate.
    # policy is the record only when status is :resolved.
    Resolution = Data.define(:status, :policy) do
      def resolved?
        status == :resolved
      end
    end

    validates :policy_key, presence: true
    validates :version, numericality: { only_integer: true, greater_than: 0 }
    validates :rule_type, inclusion: { in: RULE_TYPES }
    validates :effective_on, presence: true
    validate :expires_on_not_before_effective_on

    before_create :record_moments_at_creation
    before_update :record_expires_on_when_set

    # The one policy of tenant_identifier in force for date_of_service, as
    # recorded by as_of. The tenant filter is explicit and is applied on
    # top of the TenantScoped default scope, so another tenant's policy
    # never resolves, whatever the current TenantContext.
    #
    # An as_of at or after the database clock read here is :indeterminate,
    # whatever is in force: a policy or expiry recorded at or before that
    # as_of may still be written, so no answer for it is final.
    def self.resolve(tenant_identifier:, date_of_service:, as_of:)
      unless tenant_identifier.is_a?(::String) && !tenant_identifier.strip.empty?
        raise ArgumentError, "tenant_identifier must be present"
      end
      raise ArgumentError, "date_of_service must be a Date" unless date_of_service.instance_of?(::Date)
      unless as_of.is_a?(::Time) || as_of.is_a?(ActiveSupport::TimeWithZone)
        raise ArgumentError, "as_of must be a Time"
      end

      database_now = database_clock
      return Resolution.new(status: :indeterminate, policy: nil) unless as_of < database_now

      candidates = in_force(tenant_identifier, date_of_service, as_of).order(:id).limit(2).to_a
      case candidates.size
      when 0 then Resolution.new(status: :none_in_force, policy: nil)
      when 1 then Resolution.new(status: :resolved, policy: candidates.first)
      else Resolution.new(status: :ambiguous, policy: nil)
      end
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

    # save and save! (and so update, update!, update_attribute and
    # save(validate: false)) refuse a change to a recorded policy before
    # validation or any write.
    def save(...)
      refuse_immutable_changes!
      super
    end

    def save!(...)
      refuse_immutable_changes!
      super
    end

    # update_column and update_columns write without callbacks, so they may
    # not name an immutable column or lock_version at all, retirement
    # included, whether as an attribute or through the touch: option.
    # update_column goes through update_columns.
    def update_columns(attributes)
      refuse_immutable_columns!(update_columns_names(attributes)) if persisted?
      super
    end

    # A plain touch (updated_at) is allowed; naming an immutable column is
    # refused.
    def touch(*names, time: nil)
      refuse_immutable_columns!(names) if persisted?
      super
    end

    # touch_later writes the named columns into the instance at once and
    # to the row when the transaction commits, through a touch that names
    # no column, so the touch guard above never sees them. Naming an
    # immutable column or lock_version is refused here, before the instance
    # changes or a deferred touch is registered; a plain touch_later
    # (updated_at only) is allowed.
    def touch_later(*names)
      refuse_immutable_columns!(names) if persisted?
      super
    end

    # decrement! goes through increment!.
    def increment!(attribute, by = 1, touch: nil)
      refuse_immutable_columns!([ attribute, *touch_names(touch) ]) if persisted?
      super
    end

    # toggle! saves through update_attribute, which save refuses too; this
    # refuses before the in-memory value is flipped.
    def toggle!(attribute)
      refuse_immutable_columns!([ attribute ]) if persisted?
      super
    end

    def destroy
      refuse_removal!
      super
    end

    def delete
      refuse_removal!
      super
    end

    private

    def refuse_immutable_changes!
      return unless persisted?

      changed = IMMUTABLE_ATTRIBUTES.select { |attribute| attribute_changed?(attribute) }
      changed -= RETIREMENT_ATTRIBUTES if expires_on_being_set?
      changed << locking_column_name if locking_column_name && attribute_changed?(locking_column_name)
      return if changed.empty?

      raise ImmutablePolicyError, "a recorded policy cannot change #{changed.join(', ')}"
    end

    # Resolves each name through attribute_aliases, read at call time, so
    # an alias of a guarded column is refused like the column.
    def refuse_immutable_columns!(names)
      named = names.map do |name|
        name = name.to_s
        self.class.attribute_aliases.fetch(name, name)
      end
      refused = named & (IMMUTABLE_ATTRIBUTES + [ locking_column_name ].compact)
      return if refused.empty?

      raise ImmutablePolicyError, "a recorded policy cannot write #{refused.join(', ')} directly"
    end

    def locking_column_name
      self.class.locking_enabled? ? self.class.locking_column : nil
    end

    # Every column update_columns would write: the attribute keys, and the
    # names its touch option merges in. Keys are normalised the way Rails
    # 8.1 does (stringified, then a "touch" key removed), so a symbol or
    # string touch key is read alike.
    def update_columns_names(attributes)
      attributes = attributes.to_h.transform_keys(&:to_s)
      touch = attributes.delete("touch")
      attributes.keys + touch_names(touch)
    end

    # The column names a touch option names, read as Rails does: true is
    # updated_at only; otherwise a name or an Array of names, possibly with
    # a trailing options Hash.
    def touch_names(touch)
      return [] unless touch

      names = touch == true ? [] : Array.wrap(touch).dup
      names.extract_options!
      names
    end

    def refuse_removal!
      raise ImmutablePolicyError, "a recorded policy cannot be removed" if persisted?
    end

    def expires_on_not_before_effective_on
      return if expires_on.nil? || effective_on.nil?
      return if expires_on >= effective_on

      errors.add(:expires_on, "must be on or after effective_on")
    end

    # Retirement: expires_on set from nil to a date.
    def expires_on_being_set?
      expires_on_changed? && expires_on_in_database.nil? && !expires_on.nil?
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

    # Runs even when validation is skipped. save has already refused any
    # other change, so the only update reaching here with expires_on
    # changed is retirement, which records the database clock over any
    # caller value. The in-memory snapshot is not trusted alone: the stored
    # expires_on is re-read under a row lock and must still be nil.
    def record_expires_on_when_set
      return unless expires_on_being_set?

      confirm_expires_on_unset_in_database!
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
