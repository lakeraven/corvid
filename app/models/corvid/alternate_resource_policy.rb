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
  # from nil to a date; a changed rule is a new version.
  # expires_on_recorded_at is when expires_on was recorded and only this
  # model writes it: created_at for a policy created with an expiry, the
  # moment of the update that sets expires_on from nil otherwise. A caller
  # value is ignored on create, overwritten on that update, and invalid on
  # any other update. lock_version gives optimistic
  # locking, so two stale writers cannot both set expires_on: the second
  # raises ActiveRecord::StaleObjectError.
  #
  # Absence never verifies. No policy in force, or more than one, does
  # not resolve, and the caller must treat that as could not determine.
  class AlternateResourcePolicy < ::ActiveRecord::Base
    self.table_name = "corvid_alternate_resource_policies"

    include TenantScoped

    # Same set as corvid_ar_policies_rule_type_check.
    RULE_TYPES = %w[payer_of_last_resort].freeze

    # Columns a persisted policy never changes. expires_on is handled apart.
    # created_at is frozen because resolve reads it as the moment the
    # policy was recorded.
    FROZEN_ATTRIBUTES = %w[tenant_identifier policy_key version rule_type effective_on created_at].freeze

    # status is :resolved, :none_in_force or :ambiguous. policy is the
    # record only when status is :resolved.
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
    validate :frozen_attributes_unchanged, on: :update
    validate :expires_on_set_at_most_once, on: :update
    validate :expires_on_recorded_at_unchanged, on: :update

    before_create :record_expires_on_at_creation
    before_update :record_expires_on_when_set

    # The one policy of tenant_identifier in force for date_of_service, as
    # recorded by as_of. The tenant filter is explicit and is applied on
    # top of the TenantScoped default scope, so another tenant's policy
    # never resolves, whatever the current TenantContext.
    def self.resolve(tenant_identifier:, date_of_service:, as_of:)
      unless tenant_identifier.is_a?(::String) && !tenant_identifier.strip.empty?
        raise ArgumentError, "tenant_identifier must be present"
      end
      raise ArgumentError, "date_of_service must be a Date" unless date_of_service.instance_of?(::Date)
      unless as_of.is_a?(::Time) || as_of.is_a?(ActiveSupport::TimeWithZone)
        raise ArgumentError, "as_of must be a Time"
      end

      candidates = in_force(tenant_identifier, date_of_service, as_of).order(:id).limit(2).to_a
      case candidates.size
      when 0 then Resolution.new(status: :none_in_force, policy: nil)
      when 1 then Resolution.new(status: :resolved, policy: candidates.first)
      else Resolution.new(status: :ambiguous, policy: nil)
      end
    end

    def self.in_force(tenant_identifier, date_of_service, as_of)
      where(tenant_identifier: tenant_identifier)
        .where(effective_on: ..date_of_service)
        .where(created_at: ..as_of)
        .where("expires_on IS NULL OR expires_on >= ? OR expires_on_recorded_at > ?", date_of_service, as_of)
    end
    private_class_method :in_force

    private

    def expires_on_not_before_effective_on
      return if expires_on.nil? || effective_on.nil?
      return if expires_on >= effective_on

      errors.add(:expires_on, "must be on or after effective_on")
    end

    def frozen_attributes_unchanged
      FROZEN_ATTRIBUTES.each do |attribute|
        errors.add(attribute, "cannot change on a recorded policy") if attribute_changed?(attribute)
      end
    end

    def expires_on_set_at_most_once
      return unless expires_on_changed?
      return if expires_on_in_database.nil?

      errors.add(:expires_on, "is already set and cannot change")
    end

    # The one update that may touch expires_on_recorded_at is the one that
    # sets expires_on from nil, and record_expires_on_when_set overwrites
    # whatever the caller gave there.
    def expires_on_recorded_at_unchanged
      return unless expires_on_recorded_at_changed?
      return if expires_on_being_set?

      errors.add(:expires_on_recorded_at, "is recorded by the policy and cannot be set")
    end

    def expires_on_being_set?
      expires_on_changed? && expires_on_in_database.nil? && !expires_on.nil?
    end

    # created_at, updated_at and expires_on_recorded_at come from one clock
    # reading taken at save, whatever the caller gave, so the row and an
    # expiry given at creation are recorded at the same moment.
    def record_expires_on_at_creation
      now = current_time_from_proper_timezone
      self.created_at = now
      self.updated_at = now
      self.expires_on_recorded_at = expires_on.nil? ? nil : now
    end

    # Runs even when validation is skipped. Only the update that sets
    # expires_on from nil records a moment; any other change to
    # expires_on_recorded_at is discarded.
    def record_expires_on_when_set
      if expires_on_being_set?
        self.expires_on_recorded_at = Time.current
      elsif expires_on_recorded_at_changed?
        restore_attributes([ :expires_on_recorded_at ])
      end
    end
  end
end
