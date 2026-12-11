# frozen_string_literal: true

module Corvid
  # corvid#86: one time-limited grant of access to a single PRC referral
  # for one external grantee. A person creates the row. After insert the
  # row is immutable except for a one-way revoke, and it cannot be destroyed.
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
    validate :prc_referral_in_same_tenant
    validate :expires_at_strictly_in_the_future, on: :create
    validate :only_one_way_revoke, on: :update

    scope :for_grantee, ->(identifier) { where(grantee_identifier: identifier) }
    scope :open_at, ->(moment) { where(revoked_at: nil).where("expires_at > ?", moment) }
    scope :revoked, -> { where.not(revoked_at: nil) }

    before_destroy { throw(:abort) }

    # Lock, then re-check, so two staff revoking the same row at once cannot
    # both succeed. requires_new keeps a refused second revoke from aborting
    # an outer transaction.
    def revoke!(by:)
      raise ArgumentError, "by is blank" if by.blank?

      transaction(requires_new: true) do
        lock!
        raise ArgumentError, "grant is already revoked" if already_revoked?

        update!(revoked_at: Time.current, revoked_by_identifier: by)
      end
    end

    private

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
