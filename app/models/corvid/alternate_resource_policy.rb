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
  # update_attribute, update_column(s) and touch with a column name. A
  # plain touch (updated_at only) stays allowed. destroy, destroy! and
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
    # not name an immutable column at all, retirement included.
    def update_columns(attributes)
      refuse_immutable_columns!(attributes.keys) if persisted?
      super
    end

    # A plain touch (updated_at) is allowed; naming an immutable column is
    # refused.
    def touch(*names, time: nil)
      refuse_immutable_columns!(names) if persisted?
      super
    end

    def increment!(attribute, by = 1, touch: nil)
      refuse_immutable_columns!([ attribute, *Array(touch) ]) if persisted?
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
      return if changed.empty?

      raise ImmutablePolicyError, "a recorded policy cannot change #{changed.join(', ')}"
    end

    def refuse_immutable_columns!(names)
      named = names.map do |name|
        name = name.to_s
        self.class.attribute_aliases.fetch(name, name)
      end
      refused = named & IMMUTABLE_ATTRIBUTES
      return if refused.empty?

      raise ImmutablePolicyError, "a recorded policy cannot write #{refused.join(', ')} directly"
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
    # caller value.
    def record_expires_on_when_set
      return unless expires_on_being_set?

      now = self.class.database_clock
      self.expires_on_recorded_at = now
      self.updated_at = now
    end
  end
end
