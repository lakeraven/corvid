# frozen_string_literal: true

module Corvid
  # A deferred referral offered for re-review by DeferredReviewQueue, with
  # its cost and the balance (floored to cents) at that moment. Append-only:
  # save, column and counter updates, destroy and delete are refused.
  class DeferredReviewOffer < ::ActiveRecord::Base
    self.table_name = "corvid_deferred_review_offers"

    include TenantScoped
    include CurrencyImmutable

    # Same value as corvid_deferred_review_offers_reason_check.
    REASONS = %w[priority_not_recorded].freeze

    # Loaded through the tenant scope: a referral in another tenant is missing.
    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    has_one :outcome, class_name: "Corvid::DeferredReviewOutcome", inverse_of: :deferred_review_offer

    validates :estimated_cost_cents, numericality: { only_integer: true, greater_than: 0 }
    validates :balance_cents, numericality: { only_integer: true }
    validates :offered_at, presence: true
    validates :reason, inclusion: { in: REASONS }, allow_nil: true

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
