# frozen_string_literal: true

module Corvid
  # One status change of a community referral (corvid#411). Append-only: a
  # correction is a later row, never an edit or a delete of this one.
  #
  # Read-only in this slice (corvid#1139): nothing can be saved, updated or
  # destroyed through this model until the referral gains the writer that
  # records its own history. Class-level writes such as Model.delete, insert_all,
  # update_all and delete_all bypass the model; the database constraints
  # still refuse an unknown status, a blank actor or tenant, a sequence
  # below 1 or repeated for the referral, a reason that does not belong to
  # the destination, a from_status that is not null exactly on sequence 1,
  # and a (from_status, to_status) pair that is not an allowed edge.
  class CommunityReferralTransition < ::ActiveRecord::Base
    self.table_name = "corvid_community_referral_transitions"

    include TenantScoped

    belongs_to :community_referral, class_name: "Corvid::CommunityReferral", inverse_of: :transitions

    before_destroy { throw(:abort) }

    class << self
      # increment! and decrement! write through here and skip callbacks.
      def update_counters(*)
        raise ::ActiveRecord::ReadOnlyRecord, "#{name} is marked as readonly"
      end
    end

    def readonly?
      true
    end

    # delete skips callbacks and the readonly check, so refuse it here.
    def delete
      raise ::ActiveRecord::ReadOnlyRecord, "#{self.class.name} is marked as readonly"
    end
  end
end
