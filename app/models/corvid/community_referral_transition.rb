# frozen_string_literal: true

module Corvid
  # One status change of a community referral. Append-only: a correction is
  # a later row, never an edit or a delete of this one. Every column is
  # immutable after insert. A persisted row is read-only, so save, column
  # updates, counter updates, and touch are refused.
  #
  # destroy is refused. delete, delete_all, update_all, and raw SQL bypass
  # callbacks and are not guarded by the model.
  #
  # A row can be created only by CommunityReferral, from initiate! or
  # transition!. A direct create is refused even when the values would match
  # the history. Sequence 1 must be from nothing to initiated, with no
  # earlier row for this referral and tenant. Each later row must follow
  # sequence N-1 for that same referral and tenant: from_status equals that
  # row's to_status and the referral's current status, and to_status is an
  # allowed edge. Those reads filter on tenant_identifier.
  #
  # occurred_at must already be a Time, an ActiveSupport::TimeWithZone, or
  # a DateTime. A String, a Date, or an Integer is refused rather than cast,
  # so a bare date is not stored as midnight in some zone. The moment cannot
  # be more than five minutes ahead of the clock, and cannot be earlier than
  # the previous row on the same referral. A 4-minute-ahead opening timestamp
  # blocks a default-time transition until the clock catches up.
  #
  # actor_identifier must already be a String, non-blank after stripping.
  # reason_code must be nil or a String. A boolean, a number, or a symbol
  # is refused rather than cast.
  #
  # reason_code is required for declined and unable_to_reach, from that
  # destination's own list, and must be nil for every other destination.
  # The referral must belong to this row's tenant. A miss is the same error
  # either way and does not repeat the caller's id.
  class CommunityReferralTransition < ::ActiveRecord::Base
    self.table_name = "corvid_community_referral_transitions"

    include TenantScoped

    attr_readonly :id, :tenant_identifier, :community_referral_id, :sequence,
      :from_status, :to_status, :actor_identifier, :reason_code, :occurred_at,
      :created_at, :updated_at

    # Set only by CommunityReferral around its own history insert.
    WRITER_KEY = :corvid_community_referral_transition_writer

    # Raw values occurred_at may be. Anything else would be cast by guessing.
    TIME_TYPES = [ ::Time, ::ActiveSupport::TimeWithZone, ::DateTime ].freeze

    # How far ahead of the server clock occurred_at may be.
    FUTURE_TOLERANCE = 5.minutes

    belongs_to :community_referral, class_name: "Corvid::CommunityReferral", inverse_of: :transitions

    validates :sequence, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
    validates :to_status, inclusion: { in: CommunityReferral::STATUSES }
    validates :from_status, inclusion: { in: CommunityReferral::STATUSES }, allow_nil: true
    validates :actor_identifier, :occurred_at, presence: true
    validate :actor_identifier_is_a_string
    validate :reason_code_is_a_string
    validate :referral_records_history
    validate :history_matches_chain
    validate :reason_code_matches_destination
    validate :occurred_at_is_a_time
    validate :occurred_at_not_too_far_ahead
    validate :occurred_at_not_before_previous
    validate :community_referral_in_same_tenant

    before_validation :strip_actor_identifier
    before_create :abort_unless_referral_records_history
    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    class << self
      # increment! and decrement! write through here and skip callbacks.
      # update_all is not guarded.
      def update_counters(*)
        raise ::ActiveRecord::ReadOnlyRecord, "#{name} is marked as readonly"
      end

      def with_referral_authority(referral)
        stack = (Thread.current[WRITER_KEY] ||= [])
        stack << referral
        yield
      ensure
        stack&.pop
      end
      private :with_referral_authority
    end

    def readonly?
      persisted? || super
    end

    def save(...)
      return false if readonly?

      super
    end

    def update_attribute(*)
      return false if readonly?

      super
    end

    # Keep assignment in memory. load_defaults 8.1 would raise on a persisted
    # attr_readonly column, and the append-only spec assigns before save.
    # Persistence is still refused by readonly?.
    def write_attribute(attr_name, value)
      name = attr_name.to_s
      name = self.class.attribute_aliases[name] || name
      name = @primary_key if name == "id" && @primary_key
      _write_attribute(name, value)
    end

    def _write_attribute(attr_name, value)
      if new_record? || !self.class.readonly_attribute?(attr_name.to_s)
        super
      else
        @attributes.write_from_user(attr_name.to_s, value)
      end
    end

    private

    # Strip only a real String. Reassigning a cast boolean or number would
    # replace the raw value and hide it from the type check.
    def strip_actor_identifier
      raw = actor_identifier_before_type_cast
      return unless raw.is_a?(::String)

      self.actor_identifier = raw.strip
    end

    def actor_identifier_is_a_string
      raw = actor_identifier_before_type_cast
      return if raw.is_a?(::String) && !raw.strip.empty?

      errors.add(:actor_identifier, "must be a non-blank string")
    end

    def reason_code_is_a_string
      raw = reason_code_before_type_cast
      return if raw.nil? || raw.is_a?(::String)

      errors.add(:reason_code, "must be a string")
    end

    def recorded_by_referral?
      writer = Array(Thread.current[WRITER_KEY]).last
      return false unless writer

      writer.id == community_referral_id && writer.tenant_identifier == tenant_identifier
    end

    def referral_records_history
      return if recorded_by_referral?

      errors.add(:base, "can only be recorded by the community referral")
    end

    def history_matches_chain
      return if history_consistent?

      errors.add(:base, "is not consistent with the referral history")
    end

    def abort_unless_referral_records_history
      throw(:abort) unless recorded_by_referral? && history_consistent?
    end

    def history_consistent?
      return false if community_referral_id.blank? || tenant_identifier.blank?
      return false unless sequence.is_a?(::Integer) && sequence >= 1

      sequence == 1 ? opening_history_row? : continuation_history_row?
    end

    def opening_history_row?
      from_status.nil? && to_status == "initiated" && !earlier_history_row?
    end

    def earlier_history_row?
      transitions_for_same_referral.where("sequence < ?", sequence).exists?
    end

    def continuation_history_row?
      previous_to = transitions_for_same_referral.where(sequence: sequence - 1).pick(:to_status)
      return false if previous_to.nil?

      from_status == previous_to && from_status == referral_status_for_history && allowed_history_edge?
    end

    def allowed_history_edge?
      CommunityReferral::ALLOWED_TRANSITIONS.fetch(from_status, []).include?(to_status)
    end

    def referral_status_for_history
      CommunityReferral.unscoped.where(
        id: community_referral_id,
        tenant_identifier: tenant_identifier
      ).pick(:status)
    end

    def transitions_for_same_referral
      self.class.unscoped.where(
        tenant_identifier: tenant_identifier,
        community_referral_id: community_referral_id
      )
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
