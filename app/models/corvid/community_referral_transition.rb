# frozen_string_literal: true

module Corvid
  # One status change of a community referral (corvid#411). Append-only: a
  # correction is a later row, never an edit or a delete of this one. Every
  # column is immutable after insert. A persisted row is read-only, so save,
  # column updates, counter updates, touch, destroy and instance delete are
  # refused. Class-level writes such as Model.delete, insert_all, update_all
  # and delete_all bypass the model; the database constraints still refuse a
  # row that breaks the lifecycle rules.
  #
  # A row can be created only by CommunityReferral (corvid#1140): a direct
  # create is refused even when the values would match the history. In this
  # slice the referral writes only the opening row, sequence 1 from nothing
  # to initiated, with no earlier row for this referral and tenant. Any other
  # row is refused until transition! adds the continuation check
  # (corvid#1142).
  class CommunityReferralTransition < Corvid::ApplicationRecord
    self.table_name = "corvid_community_referral_transitions"

    include TenantScoped

    attr_readonly :id, :tenant_identifier, :community_referral_id, :sequence,
      :from_status, :to_status, :actor_identifier, :reason_code, :occurred_at,
      :created_at, :updated_at

    # Set only by CommunityReferral around its own history insert.
    WRITER_KEY = :corvid_community_referral_transition_writer

    belongs_to :community_referral, class_name: "Corvid::CommunityReferral", inverse_of: :transitions

    validates :sequence, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
    validates :to_status, inclusion: { in: CommunityReferral::STATUSES }
    validates :from_status, inclusion: { in: CommunityReferral::STATUSES }, allow_nil: true
    validates :actor_identifier, :occurred_at, presence: true
    validate :referral_records_history
    validate :history_matches_chain

    before_create :abort_unless_referral_records_history
    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    class << self
      # increment! and decrement! write through here and skip callbacks.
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

    # delete skips callbacks and the readonly check, so refuse it here.
    def delete
      raise ::ActiveRecord::ReadOnlyRecord, "#{self.class.name} is marked as readonly"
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

    # Only the opening row is consistent in this slice. Fails closed: a
    # later sequence is refused until corvid#1142 adds the continuation rule.
    def history_consistent?
      return false if community_referral_id.blank? || tenant_identifier.blank?
      return false unless sequence.is_a?(::Integer) && sequence == 1

      opening_history_row?
    end

    def opening_history_row?
      from_status.nil? && to_status == "initiated" && !earlier_history_row?
    end

    def earlier_history_row?
      transitions_for_same_referral.where("sequence < ?", sequence).exists?
    end

    def transitions_for_same_referral
      self.class.unscoped.where(
        tenant_identifier: tenant_identifier,
        community_referral_id: community_referral_id
      )
    end
  end
end
