# frozen_string_literal: true

module Corvid
  # The point-of-care badge (#439): PRC eligibility and the AI/AN
  # cost-sharing exemption at a glance for one person on one day.
  #
  # Nothing here decides eligibility or exemption. It reads what was already
  # recorded: the CostSharingExemption effective on the day (not filtered by
  # facility), and the latest PrcEligibilityDecision for the requested
  # facility decided by the end of the day. Each is :active, :inactive or
  # :unknown.
  #
  # Why decided_at and not as_of_date. TribalEligibilityService.decide asks
  # the adapter at the moment of the call (verify_tribal_enrollment,
  # verify_identity_documents, verify_residency) and never passes as_of_date
  # to it, so the evidence behind a row is as old as its decided_at; the
  # as_of_date column is only a label. The decision used is therefore the
  # facility's row with the latest decided_at on or before the end of the
  # requested day in Time.zone (then the highest id), whatever its
  # as_of_date, and prc_eligibility_checked_on is the day of that decided_at
  # in Time.zone.
  #
  # Readings of prc_eligibility, checked in this order:
  #   - :unknown when reason_codes is not an Array, or any element of it is
  #     not a String;
  #   - :unknown when it carries the fail-closed reason code (could not
  #     determine);
  #   - :unknown when provider_confidence is not verified or stale, for an
  #     eligible and an ineligible row alike;
  #   - :unknown when the row is eligible yet carries any of
  #     TribalEligibilityService's HARD_FAIL_REASONS (a contradiction);
  #   - :active when eligible is exactly true;
  #   - :inactive when eligible is exactly false (see the limit below);
  #   - :unknown otherwise (eligible is not exactly true or false).
  # Each :unknown above has a checked_on date. With no decision for the
  # facility by the end of the day it is :unknown with a nil checked_on.
  # An unknown is never shown as inactive, and a malformed row is never
  # shown as active.
  #
  # Known upstream limit. On main, TribalEligibilityService records missing
  # identity or residency data (an empty adapter answer) as ssn_missing or
  # off_reservation, which a stored row cannot tell apart from a real "no".
  # So :inactive means "the latest stored decision was ineligible", not
  # "determined not eligible on fully available data".
  #
  # No freshness window is applied to the PRC decision; checked_on is shown
  # instead so staff can judge it. Whether an old decision should read as
  # unknown is an open policy point, not decided here.
  #
  # The badge carries no financial detail and no identifier: no person,
  # facility, tenant, evidence, recorder or reason code. It is frozen and
  # persists nothing. Reads are tenant-scoped and raise
  # MissingTenantContextError without a tenant context, or with a blank one.
  # Both reads ignore any scope the caller chained or set (a scoping or an
  # unscoped block on either model): each query starts from unscoped with an
  # explicit tenant_identifier condition for the current tenant context.
  class PointOfCareBadge < ::Data.define(:cost_sharing_exemption, :prc_eligibility, :prc_eligibility_checked_on)
    EXEMPTION_BADGE = { "exempt" => :active, "not_exempt" => :inactive, "unknown" => :unknown }.freeze

    # TribalEligibilityService's :provider_unavailable_fail_closed reason
    # code (one of its HARD_FAIL_REASONS), as persisted in
    # PrcEligibilityDecision.reason_codes: the check could not be made, so
    # the decision means "could not determine", not "no".
    COULD_NOT_DETERMINE_REASON = :provider_unavailable_fail_closed.to_s.freeze

    # TribalEligibilityService's HARD_FAIL_REASONS as persisted strings. Any
    # of them on an eligible row contradicts it.
    HARD_FAIL_REASONS = TribalEligibilityService::HARD_FAIL_REASONS.map(&:to_s).freeze

    # The provider answers that let a row read as yes or no. Any other
    # stored confidence, on an eligible or an ineligible row, is unknown.
    USABLE_CONFIDENCES = %w[verified stale].freeze

    # person_identifier must be a non-blank String, facility a non-blank
    # String with no surrounding whitespace, and on a whole Gregorian-reform
    # Date within 0001-01-01..9999-12-31; anything else raises ArgumentError
    # with a fixed message before any query.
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
        prc_eligibility_checked_on: decision&.decided_at&.in_time_zone&.to_date
      )
    end

    def self.latest_decision(person_identifier, facility, on)
      tenant = CostSharingExemption.lookup_tenant_identifier!

      PrcEligibilityDecision
        .unscoped
        .where(tenant_identifier: tenant, person_identifier: person_identifier, facility_identifier: facility)
        .where("decided_at <= ?", on.in_time_zone.end_of_day)
        .order(decided_at: :desc, id: :desc)
        .first
    end
    private_class_method :latest_decision

    def self.prc_badge(decision)
      return :unknown if decision.nil?

      codes = decision.reason_codes
      return :unknown unless codes.is_a?(::Array) && codes.all? { |code| code.instance_of?(::String) }
      return :unknown if codes.include?(COULD_NOT_DETERMINE_REASON)
      return :unknown unless USABLE_CONFIDENCES.include?(decision.provider_confidence)

      case decision.eligible
      when true then codes.intersect?(HARD_FAIL_REASONS) ? :unknown : :active
      when false then :inactive
      else :unknown
      end
    end
    private_class_method :prc_badge
  end
end
