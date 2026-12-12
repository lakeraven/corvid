# frozen_string_literal: true

module Corvid
  # The point-of-care badge (#439): PRC eligibility and the AI/AN
  # cost-sharing exemption at a glance for one person on one day.
  #
  # Nothing here decides eligibility or exemption. It reads what was already
  # recorded: the CostSharingExemption effective on the day (not filtered by
  # facility), and the latest PrcEligibilityDecision for the requested
  # facility as of the day. Each is :active, :inactive or :unknown.
  #
  # PRC is facility-scoped: only that facility's decisions are read, the
  # latest as_of_date on or before the day wins (then decided_at, then id).
  # Four readings are kept apart:
  #   - determined yes: an eligible decision, :active;
  #   - determined no: an ineligible decision, :inactive;
  #   - could not determine: an ineligible decision carrying the fail-closed
  #     reason code, :unknown with that decision's as-of date;
  #   - no record: no decision for the facility, :unknown with a nil as-of.
  # An unknown is never shown as inactive.
  #
  # No freshness window is applied to the PRC decision; its as-of date is
  # shown instead so staff can judge it. Whether an old decision should
  # read as unknown is an open policy point, not decided here.
  #
  # The badge carries no financial detail and no identifier: no person,
  # facility, tenant, evidence, recorder or reason code. It is frozen and
  # persists nothing. Reads are tenant-scoped and raise
  # MissingTenantContextError without a tenant context.
  class PointOfCareBadge < ::Data.define(:cost_sharing_exemption, :prc_eligibility, :prc_eligibility_as_of)
    EXEMPTION_BADGE = { "exempt" => :active, "not_exempt" => :inactive, "unknown" => :unknown }.freeze

    # TribalEligibilityService's :provider_unavailable_fail_closed reason
    # code (one of its HARD_FAIL_REASONS), as persisted in
    # PrcEligibilityDecision.reason_codes: the check could not be made, so
    # the ineligible decision means "could not determine", not "no".
    COULD_NOT_DETERMINE_REASON = :provider_unavailable_fail_closed.to_s.freeze

    # person_identifier must be a non-blank String, facility a non-blank
    # String with no surrounding whitespace, and on a whole Gregorian-reform
    # Date; anything else raises ArgumentError with a fixed message before
    # any query.
    def self.for(person_identifier, facility:, on:)
      CostSharingExemption.validate_lookup_arguments!(person_identifier, on)
      unless facility.instance_of?(::String) && !facility.strip.empty? && facility == facility.strip
        raise ArgumentError, "facility must be a non-blank String with no surrounding whitespace"
      end

      exemption = CostSharingExemption.status_on(person_identifier, on: on)
      decision = latest_decision(person_identifier, facility, on)

      new(
        cost_sharing_exemption: EXEMPTION_BADGE.fetch(exemption.value, :unknown),
        prc_eligibility: prc_badge(decision),
        prc_eligibility_as_of: decision&.as_of_date
      )
    end

    def self.latest_decision(person_identifier, facility, on)
      PrcEligibilityDecision
        .where(person_identifier: person_identifier, facility_identifier: facility)
        .where("as_of_date <= ?", on)
        .order(as_of_date: :desc, decided_at: :desc, id: :desc)
        .first
    end
    private_class_method :latest_decision

    def self.prc_badge(decision)
      return :unknown if decision.nil?

      case decision.eligible
      when true then :active
      when false
        Array(decision.reason_codes).map(&:to_s).include?(COULD_NOT_DETERMINE_REASON) ? :unknown : :inactive
      else :unknown
      end
    end
    private_class_method :prc_badge
  end
end
