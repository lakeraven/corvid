# frozen_string_literal: true

module Corvid
  # One status change of a community referral. Append-only: a correction is
  # a later row, never an edit or a delete of this one.
  #
  # occurred_at must already be a Time, an ActiveSupport::TimeWithZone, or
  # a DateTime. A String, a Date, or an Integer is refused rather than cast,
  # so a bare date is not stored as midnight in some zone. The moment cannot
  # be more than five minutes ahead of the clock, and cannot be earlier than
  # the previous row on the same referral.
  #
  # reason_code is required for declined and unable_to_reach, from that
  # destination's own list, and must be nil for every other destination.
  # The referral must belong to this row's tenant. A miss is the same error
  # either way and does not repeat the caller's id.
  class CommunityReferralTransition < ::ActiveRecord::Base
    self.table_name = "corvid_community_referral_transitions"

    include TenantScoped

    # Raw values occurred_at may be. Anything else would be cast by guessing.
    TIME_TYPES = [ ::Time, ::ActiveSupport::TimeWithZone, ::DateTime ].freeze

    # How far ahead of the server clock occurred_at may be.
    FUTURE_TOLERANCE = 5.minutes

    belongs_to :community_referral, class_name: "Corvid::CommunityReferral", inverse_of: :transitions

    validates :sequence, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
    validates :to_status, inclusion: { in: CommunityReferral::STATUSES }
    validates :from_status, inclusion: { in: CommunityReferral::STATUSES }, allow_nil: true
    validates :actor_identifier, :occurred_at, presence: true
    validate :reason_code_matches_destination
    validate :occurred_at_is_a_time
    validate :occurred_at_not_too_far_ahead
    validate :occurred_at_not_before_previous
    validate :community_referral_in_same_tenant

    before_validation :strip_actor_identifier
    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    private

    def strip_actor_identifier
      return unless actor_identifier.is_a?(::String)

      self.actor_identifier = actor_identifier.strip
    end

    def reason_code_matches_destination
      case to_status
      when "declined"
        errors.add(:reason_code, "is not a decline reason") unless decline_reason?
      when "unable_to_reach"
        errors.add(:reason_code, "is not an unreachable reason") unless unreachable_reason?
      else
        errors.add(:reason_code, "must be blank") unless reason_code.nil?
      end
    end

    def decline_reason?
      CommunityReferral::DECLINE_REASONS.include?(reason_code)
    end

    def unreachable_reason?
      CommunityReferral::UNREACHABLE_REASONS.include?(reason_code)
    end

    def occurred_at_is_a_time
      return if occurred_at_before_type_cast.nil? || time_input?

      errors.add(:occurred_at, "is not a valid time")
    end

    def occurred_at_not_too_far_ahead
      moment = accepted_occurred_at
      return if moment.nil? || moment <= Time.current + FUTURE_TOLERANCE

      errors.add(:occurred_at, "cannot be more than five minutes ahead")
    end

    def occurred_at_not_before_previous
      moment = accepted_occurred_at
      previous = previous_occurred_at
      return if moment.nil? || previous.nil? || moment >= previous

      errors.add(:occurred_at, "cannot be earlier than the previous transition")
    end

    # Unscoped, then filtered by this row's tenant, so a referral that only
    # exists in another tenant is a mismatch and not a silent miss.
    def community_referral_in_same_tenant
      return if community_referral_id.blank? || tenant_identifier.blank?

      referral_tenant = CommunityReferral.unscoped.where(id: community_referral_id).pick(:tenant_identifier)
      return if referral_tenant == tenant_identifier

      errors.add(:community_referral, "must belong to the same tenant")
    end

    def time_input?
      raw = occurred_at_before_type_cast
      TIME_TYPES.any? { |type| raw.is_a?(type) }
    end

    def accepted_occurred_at
      return unless time_input?

      occurred_at if occurred_at.is_a?(::Time) || occurred_at.is_a?(::ActiveSupport::TimeWithZone) ||
        occurred_at.is_a?(::DateTime)
    end

    def previous_occurred_at
      return if community_referral_id.blank? || tenant_identifier.blank?

      scope = self.class.unscoped.where(
        tenant_identifier: tenant_identifier,
        community_referral_id: community_referral_id
      )
      scope = scope.where.not(id: id) if id.present?
      scope.order(sequence: :desc).pick(:occurred_at)
    end
  end
end
