# frozen_string_literal: true

module Corvid
  # corvid#328: one version of a tenant's alternate-resource policy.
  #
  # This slice has one rule type, payer_of_last_resort, the federal
  # baseline: every AlternateResourceCheck::RESOURCE_TYPES entry must be
  # unavailable and current for the date of service (42 CFR 136.61).
  #
  # A policy is in force on a date of service when effective_on is on or
  # before it and expires_on is nil or on or after it. A persisted row is
  # immutable except that expires_on may be set once, from nil to a date;
  # a changed rule is a new version. lock_version gives optimistic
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
        .where("expires_on IS NULL OR expires_on >= ?", date_of_service)
        .where(created_at: ..as_of)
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
  end
end
