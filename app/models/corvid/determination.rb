# frozen_string_literal: true

module Corvid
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

    # A determination is a PRC/eligibility decision. Records outside that
    # path (social care referrals) cannot carry one. before_save uses the
    # same predicate, so skipping validation cannot attach one either.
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
      determinable.nil? || determinable.class.include?(Corvid::Determinable)
    end

    def set_determined_at
      self.determined_at ||= Time.current
    end
  end
end
