# frozen_string_literal: true

module Corvid
  # The point-of-care badge (#439): PRC eligibility and the AI/AN
  # cost-sharing exemption at a glance for one person on one day.
  #
  # Nothing here decides eligibility or exemption. It reads what was already
  # recorded: the CostSharingExemption effective on the day, and the latest
  # PrcEligibilityDecision as of the day. Each is :active, :inactive or
  # :unknown. An unknown (no record, nothing effective, no decision) is
  # never shown as inactive. No freshness window is applied to the PRC
  # decision; its as-of date is shown instead so staff can judge it.
  #
  # The badge carries no financial detail and no identifier: no person,
  # facility, tenant, evidence, recorder or reason code. It is frozen and
  # persists nothing. Reads are tenant-scoped and raise
  # MissingTenantContextError without a tenant context.
  class PointOfCareBadge < ::Data.define(:cost_sharing_exemption, :prc_eligibility, :prc_eligibility_as_of)
    EXEMPTION_BADGE = { "exempt" => :active, "not_exempt" => :inactive, "unknown" => :unknown }.freeze

    # person_identifier must be a non-blank String and on a Date; anything
    # else raises ArgumentError with a fixed message before any query.
    def self.for(person_identifier, on:)
      CostSharingExemption.validate_lookup_arguments!(person_identifier, on)

      exemption = CostSharingExemption.status_on(person_identifier, on: on)
      decision = latest_decision(person_identifier, on)

      new(
        cost_sharing_exemption: EXEMPTION_BADGE.fetch(exemption.value, :unknown),
        prc_eligibility: prc_badge(decision),
        prc_eligibility_as_of: decision&.as_of_date
      )
    end

    def self.latest_decision(person_identifier, on)
      PrcEligibilityDecision
        .where(person_identifier: person_identifier)
        .where("as_of_date <= ?", on)
        .order(decided_at: :desc, id: :desc)
        .first
    end
    private_class_method :latest_decision

    def self.prc_badge(decision)
      case decision&.eligible
      when true then :active
      when false then :inactive
      else :unknown
      end
    end
    private_class_method :prc_badge
  end
end
