# frozen_string_literal: true

require "test_helper"

# corvid#439 (slice 1): the point-of-care badge. Active PRC eligibility and
# cost-sharing exemption at a glance, with no financial or identifying detail.
# Nothing is persisted; unknown is never reported as inactive.
#
# Amended after review: the PRC reading is per facility (facility: is
# required), the decision used is the latest by as_of_date, a fail-closed
# "could not determine" decision reads as unknown rather than inactive, and
# on: must be a plain calendar day.
class Corvid::PointOfCareBadgeTest < ActiveSupport::TestCase
  TENANT = "tnt_439"
  OTHER_TENANT = "tnt_439_other"
  FACILITY = "fac_439"
  OTHER_FACILITY = "fac_439_b"
  COULD_NOT_DETERMINE = "provider_unavailable_fail_closed"
  PERSON = "pt_439_a"
  EVIDENCE = "evd_439_a"
  ON = Date.new(2026, 6, 15)
  BADGE_KEYS = %i[cost_sharing_exemption prc_eligibility prc_eligibility_as_of].freeze

  def record_exemption(**attrs)
    Corvid::CostSharingExemption.create!(
      {
        facility_identifier: FACILITY,
        person_identifier: PERSON,
        status: "exempt",
        effective_on: Date.new(2026, 1, 1),
        effective_through: Date.new(2026, 12, 31),
        evidence_reference: EVIDENCE,
        recorded_by_identifier: "usr_439",
        recorded_at: Time.utc(2026, 1, 5, 12, 0, 0)
      }.merge(attrs)
    )
  end

  def record_decision(**attrs)
    Corvid::PrcEligibilityDecision.create!(
      {
        person_identifier: PERSON,
        facility_identifier: FACILITY,
        decided_at: Time.utc(2026, 6, 1, 9, 0, 0),
        as_of_date: Date.new(2026, 6, 1),
        eligible: true,
        reason_codes: []
      }.merge(attrs)
    )
  end

  def badge(person = PERSON, facility: FACILITY, on: ON)
    Corvid::PointOfCareBadge.for(person, facility: facility, on: on)
  end

  # The argument itself is refused: an ArgumentError that is about the
  # value, not about the method's keywords.
  def assert_argument_refused(label, &block)
    error = assert_raises(ArgumentError, "#{label} should raise", &block)
    refute_match(/keyword/, error.message, "#{label} should be refused for its value")
  end

  # -- the issue's scenario -------------------------------------------------

  test "an active cost-sharing exemption shows as active without financial detail" do
    with_tenant(TENANT) do
      record_exemption
      record_decision(reason_codes: [ "enrolled" ])

      result = badge

      assert result.frozen?
      assert_equal :active, result.cost_sharing_exemption
      assert_equal :active, result.prc_eligibility
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_as_of
      assert_equal(
        {
          cost_sharing_exemption: :active,
          prc_eligibility: :active,
          prc_eligibility_as_of: Date.new(2026, 6, 1)
        },
        result.to_h
      )
    end
  end

  test "to_h has exactly the three badge keys and nothing identifying or financial" do
    with_tenant(TENANT) do
      record_exemption
      record_decision(reason_codes: [ "enrolled" ])

      hash = badge.to_h

      assert_equal BADGE_KEYS.sort, hash.keys.sort
      flattened = hash.to_a.flatten.map(&:to_s)
      [ PERSON, EVIDENCE, FACILITY, TENANT, "usr_439", "enrolled" ].each do |secret|
        assert flattened.none? { |text| text.include?(secret) }, "#{secret} leaked into #{hash.inspect}"
      end
    end
  end

  test "inspect and to_s do not contain the person identifier or evidence reference" do
    with_tenant(TENANT) do
      record_exemption
      record_decision

      [ badge, badge("pt_439_none") ].each do |result|
        [ result.inspect, result.to_s ].each do |text|
          refute_includes text, PERSON
          refute_includes text, "pt_439_none"
          refute_includes text, EVIDENCE
        end
      end
    end
  end

  test "building a badge persists nothing" do
    with_tenant(TENANT) do
      record_exemption
      record_decision

      assert_no_difference(
        [ "Corvid::CostSharingExemption.unscoped.count", "Corvid::PrcEligibilityDecision.unscoped.count" ]
      ) { badge }
    end
  end

  # -- cost-sharing exemption -----------------------------------------------

  test "a recorded not_exempt finding shows as inactive" do
    with_tenant(TENANT) do
      record_exemption(status: "not_exempt")

      assert_equal :inactive, badge.cost_sharing_exemption
    end
  end

  test "no exemption and no decision is unknown for both, never inactive" do
    with_tenant(TENANT) do
      result = badge

      assert_equal :unknown, result.cost_sharing_exemption
      assert_equal :unknown, result.prc_eligibility
      assert_nil result.prc_eligibility_as_of
      assert_equal(
        { cost_sharing_exemption: :unknown, prc_eligibility: :unknown, prc_eligibility_as_of: nil },
        result.to_h
      )
    end
  end

  test "an exemption that is not effective on the date is unknown, never inactive" do
    with_tenant(TENANT) do
      record_exemption(effective_on: Date.new(2025, 1, 1), effective_through: Date.new(2025, 12, 31))

      assert_equal :unknown, badge.cost_sharing_exemption
    end
  end

  test "the exemption is read as of the requested date" do
    with_tenant(TENANT) do
      record_exemption

      assert_equal :active, badge(on: Date.new(2026, 12, 31)).cost_sharing_exemption
      assert_equal :unknown, badge(on: Date.new(2027, 1, 1)).cost_sharing_exemption
    end
  end

  test "the exemption is distinct from PRC eligibility" do
    with_tenant(TENANT) do
      record_exemption
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ])

      result = badge

      assert_equal :active, result.cost_sharing_exemption
      assert_equal :inactive, result.prc_eligibility
    end

    clean_corvid_tables!

    with_tenant(TENANT) do
      record_exemption(status: "not_exempt")
      record_decision(eligible: true)

      result = badge

      assert_equal :inactive, result.cost_sharing_exemption
      assert_equal :active, result.prc_eligibility
    end
  end

  # -- PRC eligibility ------------------------------------------------------

  test "an ineligible decision shows as inactive with its as-of date" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ])

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_as_of
      assert_equal :unknown, result.cost_sharing_exemption
    end
  end

  test "a decision whose as_of_date is the requested date is used" do
    with_tenant(TENANT) do
      record_decision(as_of_date: ON)

      result = badge

      assert_equal :active, result.prc_eligibility
      assert_equal ON, result.prc_eligibility_as_of
    end
  end

  test "a future-dated decision is ignored" do
    with_tenant(TENANT) do
      record_decision(as_of_date: ON + 1, decided_at: Time.utc(2026, 6, 16, 9, 0, 0))

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_nil result.prc_eligibility_as_of
    end
  end

  test "a future-dated decision does not hide an earlier decision" do
    with_tenant(TENANT) do
      record_decision(eligible: false, as_of_date: Date.new(2026, 6, 1), decided_at: Time.utc(2026, 6, 1, 9, 0, 0))
      record_decision(eligible: true, as_of_date: ON + 1, decided_at: Time.utc(2026, 6, 16, 9, 0, 0))

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_as_of
    end
  end

  test "the decision with the latest as_of_date is used, even when an older one was decided later" do
    with_tenant(TENANT) do
      record_decision(eligible: false, as_of_date: Date.new(2026, 6, 10), decided_at: Time.utc(2026, 6, 10, 9, 0, 0))
      record_decision(eligible: true, as_of_date: Date.new(2024, 1, 15), decided_at: Time.utc(2026, 6, 12, 9, 0, 0))

      result = badge(on: Date.new(2026, 6, 15))

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_as_of
    end
  end

  test "the latest as_of_date wins in either insertion order" do
    with_tenant(TENANT) do
      record_decision(eligible: true, as_of_date: Date.new(2024, 1, 15), decided_at: Time.utc(2026, 6, 12, 9, 0, 0))
      record_decision(eligible: false, as_of_date: Date.new(2026, 6, 10), decided_at: Time.utc(2026, 6, 10, 9, 0, 0))

      result = badge(on: Date.new(2026, 6, 15))

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_as_of
    end
  end

  test "the latest decision by decided_at is used when as_of_date is the same" do
    with_tenant(TENANT) do
      as_of = Date.new(2026, 5, 1)
      record_decision(eligible: false, as_of_date: as_of, decided_at: Time.utc(2026, 6, 10, 9, 0, 0))
      record_decision(eligible: true, as_of_date: as_of, decided_at: Time.utc(2026, 5, 1, 9, 0, 0))

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal as_of, result.prc_eligibility_as_of
    end
  end

  test "the highest id wins when as_of_date and decided_at are the same" do
    with_tenant(TENANT) do
      at = Time.utc(2026, 6, 1, 9, 0, 0)
      as_of = Date.new(2026, 6, 1)
      record_decision(eligible: true, decided_at: at, as_of_date: as_of)
      record_decision(eligible: false, decided_at: at, as_of_date: as_of)

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal as_of, result.prc_eligibility_as_of
    end

    clean_corvid_tables!

    with_tenant(TENANT) do
      at = Time.utc(2026, 6, 1, 9, 0, 0)
      as_of = Date.new(2026, 6, 1)
      record_decision(eligible: false, decided_at: at, as_of_date: as_of)
      record_decision(eligible: true, decided_at: at, as_of_date: as_of)

      assert_equal :active, badge.prc_eligibility
    end
  end

  # -- could not determine is not "no" ---------------------------------------

  test "a fail-closed could-not-determine decision is unknown, with its as-of date" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ COULD_NOT_DETERMINE ], as_of_date: Date.new(2026, 6, 10))

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_as_of
    end
  end

  test "could-not-determine among other reason codes is still unknown" do
    with_tenant(TENANT) do
      record_decision(
        eligible: false,
        reason_codes: [ "not_enrolled", COULD_NOT_DETERMINE ],
        as_of_date: Date.new(2026, 6, 10)
      )

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_as_of
    end
  end

  test "a later could-not-determine decision hides an earlier eligible decision" do
    with_tenant(TENANT) do
      record_decision(eligible: true, as_of_date: Date.new(2026, 6, 1), decided_at: Time.utc(2026, 6, 1, 9, 0, 0))
      record_decision(
        eligible: false,
        reason_codes: [ COULD_NOT_DETERMINE ],
        as_of_date: Date.new(2026, 6, 10),
        decided_at: Time.utc(2026, 6, 10, 9, 0, 0)
      )

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_as_of
    end
  end

  test "a failed check is distinguishable from no decision by its as-of date" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ COULD_NOT_DETERMINE ], as_of_date: Date.new(2026, 6, 10))

      failed = badge
      none = badge("pt_439_none")

      assert_equal :unknown, failed.prc_eligibility
      assert_equal :unknown, none.prc_eligibility
      assert_equal Date.new(2026, 6, 10), failed.prc_eligibility_as_of
      assert_nil none.prc_eligibility_as_of
    end
  end

  test "an ineligible decision with a determined reason stays inactive" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ])

      assert_equal :inactive, badge.prc_eligibility
    end
  end

  test "an ineligible decision with no reason codes stays inactive" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [])

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_as_of
    end
  end

  # -- facility --------------------------------------------------------------

  test "the PRC reading uses only the requested facility's decisions" do
    with_tenant(TENANT) do
      record_decision(
        facility_identifier: OTHER_FACILITY,
        eligible: false,
        as_of_date: Date.new(2026, 6, 1),
        decided_at: Time.utc(2026, 6, 1, 9, 0, 0)
      )
      record_decision(
        facility_identifier: FACILITY,
        eligible: true,
        as_of_date: Date.new(2026, 6, 10),
        decided_at: Time.utc(2026, 6, 10, 9, 0, 0)
      )

      other = badge(facility: OTHER_FACILITY)
      this = badge(facility: FACILITY)

      assert_equal :inactive, other.prc_eligibility
      assert_equal Date.new(2026, 6, 1), other.prc_eligibility_as_of
      assert_equal :active, this.prc_eligibility
      assert_equal Date.new(2026, 6, 10), this.prc_eligibility_as_of
    end
  end

  test "a facility with no decision is unknown even when another facility has one" do
    with_tenant(TENANT) do
      record_decision(facility_identifier: OTHER_FACILITY, eligible: true)

      result = badge(facility: FACILITY)

      assert_equal :unknown, result.prc_eligibility
      assert_nil result.prc_eligibility_as_of
    end
  end

  test "the exemption reading is not filtered by facility" do
    with_tenant(TENANT) do
      record_exemption(facility_identifier: FACILITY)

      assert_equal :active, badge(facility: OTHER_FACILITY).cost_sharing_exemption
      assert_equal :active, badge(facility: FACILITY).cost_sharing_exemption
    end

    clean_corvid_tables!

    with_tenant(TENANT) do
      record_exemption(facility_identifier: nil, status: "not_exempt")

      assert_equal :inactive, badge(facility: OTHER_FACILITY).cost_sharing_exemption
    end
  end

  test "another person's exemption and decision are not used" do
    with_tenant(TENANT) do
      record_exemption(person_identifier: "pt_439_b")
      record_decision(person_identifier: "pt_439_b")

      result = badge

      assert_equal :unknown, result.cost_sharing_exemption
      assert_equal :unknown, result.prc_eligibility
      assert_nil result.prc_eligibility_as_of
    end
  end

  # -- tenant ---------------------------------------------------------------

  test "another tenant's exemption and decision are not seen" do
    with_tenant(OTHER_TENANT) do
      record_exemption
      record_decision
    end

    with_tenant(TENANT) do
      result = badge

      assert_equal :unknown, result.cost_sharing_exemption
      assert_equal :unknown, result.prc_eligibility
      assert_nil result.prc_eligibility_as_of
    end
  end

  test "without a tenant context the badge raises MissingTenantContextError" do
    with_tenant(TENANT) do
      record_exemption
      record_decision
    end

    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_raises(Corvid::MissingTenantContextError) { badge }
  end

  # -- arguments ------------------------------------------------------------

  test "a blank or nil person_identifier raises ArgumentError" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |bad|
        assert_argument_refused("person_identifier #{bad.inspect}") { badge(bad) }
      end
    end
  end

  test "on must be a Date: a String, a Time, or nil raises ArgumentError" do
    with_tenant(TENANT) do
      record_exemption

      [ "2026-06-15", Time.utc(2026, 6, 15, 12, 0, 0), nil ].each do |bad|
        assert_argument_refused("on: #{bad.inspect}") { badge(on: bad) }
      end
    end
  end

  test "on must be on the default calendar reform: a Julian-reform Date raises ArgumentError" do
    with_tenant(TENANT) do
      record_exemption
      record_decision

      assert_argument_refused("a Julian-reform on:") { badge(on: Date.new(2026, 6, 15, Date::JULIAN)) }
    end
  end

  test "on must be a whole day: a Date with a day fraction raises ArgumentError" do
    with_tenant(TENANT) do
      record_exemption
      record_decision

      assert_argument_refused("a fractional on:") { badge(on: Date.new(2026, 6, 15) + Rational(1, 2)) }
    end
  end

  test "on is a required keyword" do
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::PointOfCareBadge.for(PERSON, facility: FACILITY) }
    end
  end

  test "facility must be a non-blank String: nil, blank, or a Symbol raises ArgumentError" do
    with_tenant(TENANT) do
      record_exemption
      record_decision

      [ nil, "", "  ", FACILITY.to_sym ].each do |bad|
        assert_argument_refused("facility: #{bad.inspect}") { badge(facility: bad) }
      end
    end
  end

  test "facility is a required keyword" do
    with_tenant(TENANT) do
      record_exemption
      record_decision

      assert_raises(ArgumentError) { Corvid::PointOfCareBadge.for(PERSON, on: ON) }
    end
  end
end
