# frozen_string_literal: true

module Corvid
  # The staff decision on one deferred review offer; it never changes the
  # referral. One per offer (also a unique index). Append-only: save, column
  # and counter updates, destroy and delete are refused.
  class DeferredReviewOutcome < ::ActiveRecord::Base
    self.table_name = "corvid_deferred_review_outcomes"

    include TenantScoped

    # Same set as corvid_deferred_review_outcomes_outcome_check.
    OUTCOMES = %w[reauthorize keep_deferred].freeze

    # Loaded through the tenant scope: an offer in another tenant is missing.
    belongs_to :deferred_review_offer, class_name: "Corvid::DeferredReviewOffer", inverse_of: :outcome

    validates :outcome, inclusion: { in: OUTCOMES }
    validates :decided_by_identifier, :decided_at, presence: true
    validates :deferred_review_offer_id, uniqueness: true

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    def self.update_counters(*)
      raise ::ActiveRecord::ReadOnlyRecord, "#{name} is marked as readonly"
    end

    def readonly?
      persisted? || super
    end

    def delete
      raise ::ActiveRecord::ReadOnlyRecord, "#{self.class.name} is marked as readonly"
    end
  end
end
