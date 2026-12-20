# frozen_string_literal: true

module Corvid
  # A referral handed to a community organisation (corvid#411). Codes only:
  # no free-text column.
  #
  # Read-only in this slice (corvid#1139). The table and its check
  # constraints land first; creation through initiate! and status changes
  # through transition! follow in later slices. Until then nothing can be
  # saved, updated or destroyed through this model, so no referral can
  # exist without its history. Class-level writes such as Model.delete, insert_all,
  # update_all and delete_all bypass the model; the database constraints
  # still refuse a row that breaks the lifecycle rules.
  class CommunityReferral < ::ActiveRecord::Base
    self.table_name = "corvid_community_referrals"

    include TenantScoped

    # Same sets as the corvid_community_referrals_* and
    # corvid_community_referral_tx_* check constraints.
    STATUSES = %w[
      initiated accepted scheduled delivered outcome_recorded declined unable_to_reach
    ].freeze
    TERMINAL_STATUSES = %w[outcome_recorded declined unable_to_reach].freeze
    ALLOWED_TRANSITIONS = {
      "initiated" => %w[accepted declined unable_to_reach].freeze,
      "accepted" => %w[scheduled declined unable_to_reach].freeze,
      "scheduled" => %w[delivered declined unable_to_reach].freeze,
      "delivered" => %w[outcome_recorded].freeze,
      "outcome_recorded" => [].freeze,
      "declined" => [].freeze,
      "unable_to_reach" => [].freeze
    }.freeze
    DECLINE_REASONS = %w[
      client_declined capacity_full service_not_offered out_of_service_area other
    ].freeze
    UNREACHABLE_REASONS = %w[
      no_contact_after_attempts invalid_contact_information client_relocated other
    ].freeze

    has_many :transitions, -> { order(sequence: :asc) },
             class_name: "Corvid::CommunityReferralTransition",
             foreign_key: :community_referral_id,
             inverse_of: :community_referral,
             dependent: :restrict_with_error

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
