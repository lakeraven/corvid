# frozen_string_literal: true

module Corvid
  # One recorded decision. The declared determinable_type must name a class
  # that includes Corvid::Determinable, and a present determinable_id must
  # load that record in this tenant. The validation and the save-time guard
  # use that same predicate.
  class Determination < ::ActiveRecord::Base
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

    validate :determinable_in_same_tenant
    validate :determinable_includes_determinable
    validates :determined_by_identifier, presence: true, unless: :decision_method_automated?
    validates :reasons_token, presence: true, if: :denied?

    before_save :enforce_determinable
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

    # Decides on the declared type, not only a loaded object. A present
    # determinable_type must name a class that includes Corvid::Determinable.
    # A present determinable_id must load (a missing row or another tenant
    # does not). before_save uses this same predicate, so skipping validation
    # cannot attach any other record.
    def determinable_includes_determinable
      return if determinable_can_carry_determination?

      errors.add(:determinable, "must include Corvid::Determinable")
    end

    def enforce_determinable
      mark = errors.count
      determinable_includes_determinable
      throw(:abort) if errors.count > mark
    end

    def determinable_can_carry_determination?
      return false if declared_type_not_determinable?
      return false if determinable_not_loaded?

      determinable.nil? || determinable.class.include?(Corvid::Determinable)
    end

    def declared_type_not_determinable?
      return false if determinable_type.blank?

      klass = determinable_type.safe_constantize
      !(klass.is_a?(Class) && klass.include?(Corvid::Determinable))
    end

    def determinable_not_loaded?
      determinable_id.present? && determinable.nil?
    end

    def set_determined_at
      self.determined_at ||= Time.current
    end
  end
end
