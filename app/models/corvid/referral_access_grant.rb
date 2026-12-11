# frozen_string_literal: true

module Corvid
  # corvid#86: one time-limited grant of access to a single PRC referral
  # for one external grantee. A person creates the row. After insert the
  # row is immutable except for a one-way revoke, and it cannot be destroyed.
  # Immutability is enforced by callback and validation. Instance writes that
  # skip callbacks are refused: touch, update_column, update_columns,
  # increment!, and decrement!. Create and update are tenant-guarded in
  # callbacks too, not only validations. Class-level writes (delete,
  # delete_all, update_all, update_counters) still bypass the model;
  # database-level enforcement is left for later.
  #
  # Who may be granted access, and under which consent, is an undecided
  # policy question (corvid#86). This model does not decide it.
  class ReferralAccessGrant < ::ActiveRecord::Base
    self.table_name = "corvid_referral_access_grants"

    include TenantScoped

    # updated_at moves when the revoke is saved. Nothing else may change.
    ALLOWED_UPDATE_ATTRIBUTES = %w[revoked_at revoked_by_identifier updated_at].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    validates :grantee_identifier, :granted_by_identifier, :expires_at, presence: true
    validate :tenant_identifier_is_current, on: :create
    validate :prc_referral_in_same_tenant
    validate :expires_at_strictly_in_the_future, on: :create
    validate :only_one_way_revoke, on: :update

    scope :for_grantee, ->(identifier) { where(grantee_identifier: identifier) }
    scope :open_at, ->(moment) { where(revoked_at: nil).where("expires_at > ?", moment) }
    scope :revoked, -> { where.not(revoked_at: nil) }

    # save(validate: false) skips validations and still runs callbacks.
    # The grant's tenant has to be the current tenant, and the referral's
    # stored tenant has to be that same value. A nil referral id or a
    # missing referral picks nil and aborts.
    before_create :abort_unless_tenant_matches_referral

    # Validations do not run for update_attribute or save(validate: false),
    # and a loaded copy's revoked_at is not the database's. Allow only a
    # first revoke of the revoke columns, re-read under a row lock. A no-op
    # save writes nothing and returns before the tenant check.
    before_update :abort_unless_one_way_revoke
    before_destroy { throw(:abort) }

    # Lock, then re-check, so two staff revoking the same row at once cannot
    # both succeed. requires_new keeps a refused second revoke from aborting
    # an outer transaction.
    def revoke!(by:)
      raise ArgumentError, "by is blank" if by.blank?
      unless tenant_identifier == Corvid::TenantContext.current_tenant_identifier
        raise ArgumentError, "grant is not in the current tenant"
      end

      transaction(requires_new: true) do
        lock!
        raise ArgumentError, "grant is already revoked" if already_revoked?

        update!(revoked_at: Time.current, revoked_by_identifier: by)
      end
    end

    # These skip validations and callbacks, so a grant cannot use them.
    # revoke! and an ordinary save go through update! / save, which do not.
    def touch(*, **)
      refuse_bypass_write
    end

    def update_column(*)
      refuse_bypass_write
    end

    def update_columns(*)
      refuse_bypass_write
    end

    def increment!(*, **)
      refuse_bypass_write
    end

    def decrement!(*, **)
      refuse_bypass_write
    end

    private

    def tenant_identifier_is_current
      return if tenant_identifier == Corvid::TenantContext.current_tenant_identifier

      errors.add(:tenant_identifier, "must be the current tenant")
    end

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end

    def expires_at_strictly_in_the_future
      return if expires_at.blank?
      return if future_time?(expires_at)

      errors.add(:expires_at, "must be later than the current time")
    end

    def future_time?(value)
      time_value?(value) && value > Time.current
    end

    def time_value?(value)
      value.is_a?(::Time) || value.is_a?(ActiveSupport::TimeWithZone)
    end

    def only_one_way_revoke
      disallowed = changed_attribute_names_to_save - ALLOWED_UPDATE_ATTRIBUTES
      disallowed.each { |attribute| errors.add(attribute, "cannot be changed") }
      return if disallowed.any? || !revoke_attributes_changing?

      errors.add(:base, "can only be revoked once") unless one_way_revoke?
    end

    def abort_unless_tenant_matches_referral
      stored_tenant = Corvid::PrcReferral.unscoped.where(id: prc_referral_id)
        .pick(:tenant_identifier)
      unless tenant_identifier == Corvid::TenantContext.current_tenant_identifier &&
        stored_tenant == tenant_identifier
        throw(:abort)
      end
    end

    def abort_unless_one_way_revoke
      return if changed_attribute_names_to_save.empty?

      unless tenant_identifier == Corvid::TenantContext.current_tenant_identifier
        throw(:abort)
      end
      throw(:abort) unless one_way_revoke_update?
    end

    def refuse_bypass_write
      raise ActiveRecord::ActiveRecordError, "grants change only through revoke!"
    end

    # updated_at alone is not a revoke. When the revoke columns change, the
    # stored pair has to still be unset and both new values have to be set.
    def one_way_revoke_update?
      return false unless changed_only_revoke_columns?
      return false unless revoke_attributes_changing?

      stored = locked_revoke_columns
      return false unless stored

      stored_revoked_at, stored_revoked_by = stored
      stored_revoked_at.nil? && stored_revoked_by.nil? &&
        revoked_at.present? && revoked_by_identifier.present?
    end

    def changed_only_revoke_columns?
      (changed_attribute_names_to_save - ALLOWED_UPDATE_ATTRIBUTES).empty?
    end

    def locked_revoke_columns
      self.class.unscoped.where(id: id).lock.pick(:revoked_at, :revoked_by_identifier)
    end

    def revoke_attributes_changing?
      will_save_change_to_attribute?(:revoked_at) ||
        will_save_change_to_attribute?(:revoked_by_identifier)
    end

    def one_way_revoke?
      revoked_at_in_database.nil? && revoked_by_identifier_in_database.nil? &&
        revoked_at.present? && revoked_by_identifier.present?
    end

    def already_revoked?
      revoked_at.present? || revoked_by_identifier.present?
    end
  end
end
