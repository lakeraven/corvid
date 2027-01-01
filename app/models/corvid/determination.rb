# frozen_string_literal: true

module Corvid
  class Determination < Corvid::ApplicationRecord
    self.table_name = "corvid_determinations"

    include TenantScoped

    belongs_to :determinable, polymorphic: true

    enum :decision_method, {
      automated: "automated",
      staff_review: "staff_review",
      committee_review: "committee_review"
    }, prefix: :decision_method

    enum :outcome, {
      approved: "approved",
      denied: "denied",
      deferred: "deferred",
      pending_review: "pending_review"
    }

    DENIAL_REVIEW_METHODS = %w[staff_review committee_review].freeze
    DENIAL_IDENTITY_FIELDS = %w[outcome decision_method determined_by_identifier reasons_token].freeze

    # A denial may be recorded only with a human reviewer method and a
    # non-blank identifier. Shared by validation and Determinable so a
    # refused denial does not write a vault reason first.
    def self.named_reviewer_for_denial?(decision_method, determined_by_identifier)
      DENIAL_REVIEW_METHODS.include?(decision_method.to_s) && determined_by_identifier.present?
    end

    validate :determinable_in_same_tenant
    validates :determined_by_identifier, presence: true, unless: :decision_method_automated?
    validates :reasons_token, presence: true, if: :denial_identity_under_review?
    validate :denial_requires_named_reviewer, if: :denial_identity_under_review?

    before_create :set_determined_at

    scope :chronological, -> { order(created_at: :asc) }
    scope :reverse_chronological, -> { order(created_at: :desc) }

    def determined_by
      Corvid.adapter.find_practitioner(determined_by_identifier) if determined_by_identifier.present?
    end

    def summary
      parts = []
      method_label = decision_method.to_s.humanize.sub("_", " ") + " decision"
      parts << method_label
      parts << outcome.to_s.humanize
      parts << reasons_token if reasons_token.present?
      parts.join(" — ")
    end

    private

    def determinable_in_same_tenant
      return unless determinable && tenant_identifier && determinable.respond_to?(:tenant_identifier)
      return if determinable.tenant_identifier == tenant_identifier

      errors.add(:determinable, "must belong to the same tenant")
    end

    # New denials, and updates that rewrite a denial's identity, fail closed.
    # Unrelated updates of a legacy denied row skip this check.
    def denial_identity_under_review?
      denied? && (new_record? || DENIAL_IDENTITY_FIELDS.any? { |field| will_save_change_to_attribute?(field) })
    end

    def denial_requires_named_reviewer
      return if self.class.named_reviewer_for_denial?(decision_method, determined_by_identifier)

      unless DENIAL_REVIEW_METHODS.include?(decision_method.to_s)
        errors.add(:decision_method, "a denial requires a human reviewer")
      end
      errors.add(:determined_by_identifier, :blank) if determined_by_identifier.blank?
    end

    def set_determined_at
      self.determined_at ||= Time.current
    end
  end
end
