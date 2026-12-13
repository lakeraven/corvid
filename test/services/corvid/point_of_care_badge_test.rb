# frozen_string_literal: true

require "test_helper"

# corvid#439 (slice 1): the point-of-care badge. Active PRC eligibility and
# cost-sharing exemption at a glance, with no financial or identifying detail.
# Nothing is persisted; unknown is never reported as inactive.
#
# Amended after review: the PRC reading is per facility (facility: is
# required), a fail-closed "could not determine" decision reads as unknown
# rather than inactive, and on: must be a plain calendar day.
#
# Amendment 2: TribalEligibilityService.decide queries the adapter at the
# moment of the call, so the evidence is as old as decided_at; as_of_date is
# only a label on the row. The decision used is therefore the latest by
# decided_at (on or before the end of the day asked about, in Time.zone),
# then the highest id, and the badge shows the day it was checked. A
# malformed or contradictory decision row reads as unknown.
#
# Amendment 3: an eligible row carrying any hard-fail reason code, or any
# reason code that is not a String, reads as unknown; and an ineligible row
# reads as inactive only with a verified or stale provider answer.
class Corvid::PointOfCareBadgeTest < ActiveSupport::TestCase
  TENANT = "tnt_439"
  OTHER_TENANT = "tnt_439_other"
  FACILITY = "fac_439"
  OTHER_FACILITY = "fac_439_b"
  COULD_NOT_DETERMINE = "provider_unavailable_fail_closed"
  PERSON = "pt_439_a"
  EVIDENCE = "evd_439_a"
  ON = Date.new(2026, 6, 15)
  BADGE_KEYS = %i[cost_sharing_exemption prc_eligibility prc_eligibility_checked_on].freeze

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

  # Every row defaults to a verified provider answer, so an ineligible row
  # means "determined no" unless a test says otherwise.
  def record_decision(**attrs)
    row = {
      person_identifier: PERSON,
      facility_identifier: FACILITY,
      decided_at: Time.utc(2026, 6, 1, 9, 0, 0),
      as_of_date: Date.new(2026, 6, 1),
      eligible: true,
      provider_confidence: "verified",
      reason_codes: []
    }.merge(attrs)

    Corvid::PrcEligibilityDecision.create!(row)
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
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
      assert_equal(
        {
          cost_sharing_exemption: :active,
          prc_eligibility: :active,
          prc_eligibility_checked_on: Date.new(2026, 6, 1)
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
      assert_nil result.prc_eligibility_checked_on
      assert_equal(
        { cost_sharing_exemption: :unknown, prc_eligibility: :unknown, prc_eligibility_checked_on: nil },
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

  test "an ineligible decision shows as inactive with the day it was checked" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ])

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
      assert_equal :unknown, result.cost_sharing_exemption
    end
  end

  test "checked_on is the day of decided_at, not the as_of_date label" do
    with_tenant(TENANT) do
      record_decision(decided_at: Time.utc(2026, 6, 10, 9, 0, 0), as_of_date: Date.new(2026, 6, 3))

      result = badge

      assert_equal :active, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
      assert_instance_of Date, result.prc_eligibility_checked_on
    end
  end

  test "a forward-dated pre-check does not outrank a newer no" do
    with_tenant(TENANT) do
      record_decision(eligible: true, decided_at: Time.utc(2026, 6, 1, 9, 0, 0), as_of_date: Date.new(2026, 12, 11))
      record_decision(
        eligible: false,
        reason_codes: [ "not_enrolled" ],
        decided_at: Time.utc(2026, 12, 10, 9, 0, 0),
        as_of_date: Date.new(2026, 12, 10)
      )

      result = badge(on: Date.new(2026, 12, 12))

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 12, 10), result.prc_eligibility_checked_on
    end
  end

  test "a back-dated re-check outranks an older yes" do
    with_tenant(TENANT) do
      record_decision(eligible: true, decided_at: Time.utc(2026, 12, 5, 9, 0, 0), as_of_date: Date.new(2026, 12, 5))
      record_decision(
        eligible: false,
        reason_codes: [ "not_enrolled" ],
        decided_at: Time.utc(2026, 12, 12, 8, 0, 0),
        as_of_date: Date.new(2026, 12, 1)
      )

      result = badge(on: Date.new(2026, 12, 12))

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 12, 12), result.prc_eligibility_checked_on
    end
  end

  test "the latest decided_at wins in either insertion order" do
    with_tenant(TENANT) do
      record_decision(
        eligible: false,
        reason_codes: [ "not_enrolled" ],
        decided_at: Time.utc(2026, 12, 12, 8, 0, 0),
        as_of_date: Date.new(2026, 12, 1)
      )
      record_decision(eligible: true, decided_at: Time.utc(2026, 12, 5, 9, 0, 0), as_of_date: Date.new(2026, 12, 5))

      result = badge(on: Date.new(2026, 12, 12))

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 12, 12), result.prc_eligibility_checked_on
    end
  end

  test "an as_of_date after the requested day does not exclude a decision already made" do
    with_tenant(TENANT) do
      record_decision(
        eligible: false,
        reason_codes: [ "not_enrolled" ],
        decided_at: Time.utc(2026, 6, 10, 9, 0, 0),
        as_of_date: ON + 30
      )

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
    end
  end

  test "a decision decided at 23:59 on the requested day is used" do
    with_tenant(TENANT) do
      record_decision(eligible: true, decided_at: Time.utc(2026, 6, 1, 9, 0, 0), as_of_date: ON)
      record_decision(
        eligible: false,
        reason_codes: [ "not_enrolled" ],
        decided_at: Time.utc(2026, 6, 15, 23, 59, 0),
        as_of_date: Date.new(2026, 5, 1)
      )

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal ON, result.prc_eligibility_checked_on
    end
  end

  test "a decision decided after the end of the requested day is ignored" do
    with_tenant(TENANT) do
      record_decision(decided_at: Time.utc(2026, 6, 16, 0, 0, 0), as_of_date: ON)

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_nil result.prc_eligibility_checked_on
    end
  end

  test "a decision decided after the end of the requested day does not hide an earlier decision" do
    with_tenant(TENANT) do
      record_decision(
        eligible: false,
        reason_codes: [ "not_enrolled" ],
        decided_at: Time.utc(2026, 6, 1, 9, 0, 0),
        as_of_date: Date.new(2026, 6, 1)
      )
      record_decision(eligible: true, decided_at: Time.utc(2026, 6, 16, 0, 0, 0), as_of_date: ON)

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
    end
  end

  test "the end of the requested day and checked_on are taken in Time.zone" do
    with_tenant(TENANT) do
      # 22:00 on the 15th in Los Angeles, already the 16th in UTC.
      record_decision(
        eligible: false,
        reason_codes: [ "not_enrolled" ],
        decided_at: Time.utc(2026, 6, 16, 5, 0, 0),
        as_of_date: Date.new(2026, 6, 1)
      )
      # 01:00 on the 16th in Los Angeles.
      record_decision(eligible: true, decided_at: Time.utc(2026, 6, 16, 8, 0, 0), as_of_date: Date.new(2026, 6, 1))

      Time.use_zone("Pacific Time (US & Canada)") do
        result = badge

        assert_equal :inactive, result.prc_eligibility
        assert_equal ON, result.prc_eligibility_checked_on
      end
    end
  end

  test "the highest id wins when decided_at is the same, whatever the as_of_date" do
    with_tenant(TENANT) do
      at = Time.utc(2026, 6, 1, 9, 0, 0)
      record_decision(eligible: true, decided_at: at, as_of_date: Date.new(2026, 6, 10))
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ], decided_at: at, as_of_date: Date.new(2026, 6, 1))

      result = badge

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
    end

    clean_corvid_tables!

    with_tenant(TENANT) do
      at = Time.utc(2026, 6, 1, 9, 0, 0)
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ], decided_at: at, as_of_date: Date.new(2026, 6, 10))
      record_decision(eligible: true, decided_at: at, as_of_date: Date.new(2026, 6, 1))

      assert_equal :active, badge.prc_eligibility
    end
  end

  # -- could not determine is not "no" ---------------------------------------

  test "a fail-closed could-not-determine decision is unknown, with the day it was checked" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ COULD_NOT_DETERMINE ], decided_at: Time.utc(2026, 6, 10, 9, 0, 0))

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
    end
  end

  test "could-not-determine among other reason codes is still unknown" do
    with_tenant(TENANT) do
      record_decision(
        eligible: false,
        reason_codes: [ "not_enrolled", COULD_NOT_DETERMINE ],
        decided_at: Time.utc(2026, 6, 10, 9, 0, 0)
      )

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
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
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
    end
  end

  test "a failed check is distinguishable from no decision by the day it was checked" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ COULD_NOT_DETERMINE ], decided_at: Time.utc(2026, 6, 10, 9, 0, 0))

      failed = badge
      none = badge("pt_439_none")

      assert_equal :unknown, failed.prc_eligibility
      assert_equal :unknown, none.prc_eligibility
      assert_equal Date.new(2026, 6, 10), failed.prc_eligibility_checked_on
      assert_nil none.prc_eligibility_checked_on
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
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
    end
  end

  # -- malformed or contradictory rows fail closed ----------------------------

  %w[verified stale].each do |confidence|
    test "an eligible decision with provider_confidence #{confidence} is active" do
      with_tenant(TENANT) do
        record_decision(eligible: true, provider_confidence: confidence, reason_codes: [ "enrolled" ])

        result = badge

        assert_equal :active, result.prc_eligibility
        assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
      end
    end
  end

  { "nil" => nil, "unavailable" => "unavailable" }.each do |label, confidence|
    test "an eligible decision with provider_confidence #{label} is unknown, never active" do
      with_tenant(TENANT) do
        record_decision(eligible: true, provider_confidence: confidence, reason_codes: [ "enrolled" ])

        result = badge

        assert_equal :unknown, result.prc_eligibility
        assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
      end
    end
  end

  test "an eligible decision carrying the fail-closed reason code is unknown, never active" do
    with_tenant(TENANT) do
      record_decision(eligible: true, provider_confidence: "verified", reason_codes: [ COULD_NOT_DETERMINE ])

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
    end
  end

  NOT_AN_ARRAY_OF_REASON_CODES = {
    "a Hash keyed by the fail-closed code" => { COULD_NOT_DETERMINE => true },
    "a Hash keyed by a determined code" => { "not_enrolled" => true },
    "a String naming the fail-closed code" => COULD_NOT_DETERMINE,
    "a String naming a determined code" => "not_enrolled"
  }.freeze

  NOT_AN_ARRAY_OF_REASON_CODES.each do |label, reason_codes|
    [ true, false ].each do |eligible|
      test "reason_codes that is #{label} is unknown when eligible is #{eligible}" do
        with_tenant(TENANT) do
          record_decision(eligible: eligible, reason_codes: reason_codes)

          result = badge

          assert_equal :unknown, result.prc_eligibility
          assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
        end
      end
    end
  end

  # -- hard-fail codes contradict an eligible row -----------------------------

  HARD_FAIL_CODES = Corvid::TribalEligibilityService::HARD_FAIL_REASONS.map(&:to_s).freeze

  test "the hard-fail codes under test are the service's, as stored strings" do
    assert_includes HARD_FAIL_CODES, "not_enrolled"
    assert_includes HARD_FAIL_CODES, "ssn_missing"
    assert_includes HARD_FAIL_CODES, COULD_NOT_DETERMINE
    assert_equal 5, HARD_FAIL_CODES.size
  end

  HARD_FAIL_CODES.each do |code|
    %w[verified stale].each do |confidence|
      test "an eligible #{confidence} decision carrying hard-fail code #{code} is unknown, never active" do
        with_tenant(TENANT) do
          record_decision(eligible: true, provider_confidence: confidence, reason_codes: [ code ])

          result = badge

          assert_equal :unknown, result.prc_eligibility
          assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
        end
      end
    end

    test "an eligible decision carrying hard-fail code #{code} among informational codes is unknown" do
      with_tenant(TENANT) do
        record_decision(eligible: true, provider_confidence: "verified", reason_codes: [ "enrolled", code, "enrollment_stale" ])

        assert_equal :unknown, badge.prc_eligibility
      end
    end
  end

  test "a contradictory eligible decision hides an earlier clean eligible decision" do
    with_tenant(TENANT) do
      record_decision(eligible: true, decided_at: Time.utc(2026, 6, 1, 9, 0, 0))
      record_decision(eligible: true, reason_codes: [ "ssn_missing" ], decided_at: Time.utc(2026, 6, 10, 9, 0, 0))

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
    end
  end

  %w[verified stale].each do |confidence|
    test "the informational enrollment_stale code on an eligible #{confidence} decision stays active" do
      with_tenant(TENANT) do
        record_decision(eligible: true, provider_confidence: confidence, reason_codes: [ "enrollment_stale" ])

        result = badge

        assert_equal :active, result.prc_eligibility
        assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
      end
    end
  end

  # -- reason codes that are not Strings --------------------------------------

  NON_STRING_REASON_CODES = {
    "a nested Array naming the fail-closed code" => [ [ COULD_NOT_DETERMINE ] ],
    "a nested Array naming a determined code" => [ [ "not_enrolled" ] ],
    "an Integer" => [ 1 ],
    "a nil" => [ nil ],
    "a Hash" => [ { "not_enrolled" => true } ],
    "a true" => [ true ],
    "a String code followed by a nil" => [ "enrolled", nil ]
  }.freeze

  NON_STRING_REASON_CODES.each do |label, reason_codes|
    [ true, false ].each do |eligible|
      test "reason_codes holding #{label} is unknown when eligible is #{eligible}" do
        with_tenant(TENANT) do
          record_decision(eligible: eligible, provider_confidence: "verified", reason_codes: reason_codes)

          result = badge

          assert_equal :unknown, result.prc_eligibility
          assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
        end
      end
    end
  end

  # -- an ineligible row needs a usable provider answer too -------------------

  { "nil" => nil, "unavailable" => "unavailable" }.each do |label, confidence|
    test "an ineligible decision with provider_confidence #{label} is unknown, never inactive" do
      with_tenant(TENANT) do
        record_decision(
          eligible: false,
          provider_confidence: confidence,
          reason_codes: [ "not_enrolled" ],
          decided_at: Time.utc(2026, 6, 10, 9, 0, 0)
        )

        result = badge

        assert_equal :unknown, result.prc_eligibility
        assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
      end
    end

    test "an ineligible decision with provider_confidence #{label} and no reason codes is unknown" do
      with_tenant(TENANT) do
        record_decision(eligible: false, provider_confidence: confidence, reason_codes: [])

        result = badge

        assert_equal :unknown, result.prc_eligibility
        assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
      end
    end
  end

  %w[verified stale].each do |confidence|
    test "an ineligible decision with provider_confidence #{confidence} is inactive" do
      with_tenant(TENANT) do
        record_decision(
          eligible: false,
          provider_confidence: confidence,
          reason_codes: [ "not_enrolled" ],
          decided_at: Time.utc(2026, 6, 10, 9, 0, 0)
        )

        result = badge

        assert_equal :inactive, result.prc_eligibility
        assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
      end
    end
  end

  test "an ineligible decision without a usable provider answer hides an earlier determined no" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ], decided_at: Time.utc(2026, 6, 1, 9, 0, 0))
      record_decision(
        eligible: false,
        provider_confidence: nil,
        reason_codes: [ "not_enrolled" ],
        decided_at: Time.utc(2026, 6, 10, 9, 0, 0)
      )

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
    end
  end

  test "a malformed latest decision hides an earlier eligible decision" do
    with_tenant(TENANT) do
      record_decision(eligible: true, decided_at: Time.utc(2026, 6, 1, 9, 0, 0))
      record_decision(eligible: true, provider_confidence: nil, decided_at: Time.utc(2026, 6, 10, 9, 0, 0))

      result = badge

      assert_equal :unknown, result.prc_eligibility
      assert_equal Date.new(2026, 6, 10), result.prc_eligibility_checked_on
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
      assert_equal Date.new(2026, 6, 1), other.prc_eligibility_checked_on
      assert_equal :active, this.prc_eligibility
      assert_equal Date.new(2026, 6, 10), this.prc_eligibility_checked_on
    end
  end

  test "a facility with no decision is unknown even when another facility has one" do
    with_tenant(TENANT) do
      record_decision(facility_identifier: OTHER_FACILITY, eligible: true)

      result = badge(facility: FACILITY)

      assert_equal :unknown, result.prc_eligibility
      assert_nil result.prc_eligibility_checked_on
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
      assert_nil result.prc_eligibility_checked_on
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
      assert_nil result.prc_eligibility_checked_on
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

  test "on outside 0001-01-01..9999-12-31 raises ArgumentError before any query" do
    with_tenant(TENANT) do
      record_exemption
      record_decision

      [ Date.new(-5000, 1, 1), Date.new(0, 12, 31), Date.new(10_000, 1, 1) ].each do |bad|
        assert_no_queries do
          assert_argument_refused("on: #{bad.iso8601}") { badge(on: bad) }
        end
      end
    end
  end

  test "on of exactly 0001-01-01 or 9999-12-31 is accepted" do
    with_tenant(TENANT) do
      record_decision

      assert_equal :unknown, badge(on: Date.new(1, 1, 1)).prc_eligibility
      assert_equal :active, badge(on: Date.new(9999, 12, 31)).prc_eligibility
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

  # -- round 5: the badge ignores any scope the caller is inside --------------
  #
  # PointOfCareBadge.for builds its own tenant-scoped queries. A scoping
  # block on either model cannot hide or invent a reading, and unscoped
  # cannot widen the read past the current tenant.

  def exemptions
    Corvid::CostSharingExemption
  end

  def decisions
    Corvid::PrcEligibilityDecision
  end

  test "inside CostSharingExemption.where(status: exempt).scoping a later not_exempt correction still shows" do
    with_tenant(TENANT) do
      record_exemption(status: "exempt")
      record_exemption(status: "not_exempt")
      record_decision

      plain = badge
      scoped = exemptions.where(status: "exempt").scoping { badge }

      assert_equal :inactive, plain.cost_sharing_exemption
      assert_equal plain, scoped
    end
  end

  test "inside CostSharingExemption.where(status: not_exempt).scoping an exempt row still shows" do
    with_tenant(TENANT) do
      record_exemption(status: "exempt")

      scoped = exemptions.where(status: "not_exempt").scoping { badge }

      assert_equal :active, scoped.cost_sharing_exemption
    end
  end

  test "inside PrcEligibilityDecision.where(eligible: true).scoping a newer ineligible decision still shows" do
    with_tenant(TENANT) do
      record_exemption
      record_decision(eligible: true, decided_at: Time.utc(2026, 6, 1, 9, 0, 0))
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ], decided_at: Time.utc(2026, 6, 10, 9, 0, 0))

      plain = badge
      scoped = decisions.where(eligible: true).scoping { badge }

      assert_equal :inactive, plain.prc_eligibility
      assert_equal Date.new(2026, 6, 10), plain.prc_eligibility_checked_on
      assert_equal plain, scoped
    end
  end

  test "inside PrcEligibilityDecision.where(eligible: true).scoping a could-not-determine decision still reads unknown" do
    with_tenant(TENANT) do
      record_decision(eligible: true, decided_at: Time.utc(2026, 6, 1, 9, 0, 0))
      record_decision(eligible: false, reason_codes: [ COULD_NOT_DETERMINE ], decided_at: Time.utc(2026, 6, 10, 9, 0, 0))

      scoped = decisions.where(eligible: true).scoping { badge }

      assert_equal :unknown, scoped.prc_eligibility
      assert_equal Date.new(2026, 6, 10), scoped.prc_eligibility_checked_on
    end
  end

  test "inside PrcEligibilityDecision.where(facility_identifier: another).scoping the requested facility's decision still shows" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ], decided_at: Time.utc(2026, 6, 10, 9, 0, 0))

      plain = badge
      scoped = decisions.where(facility_identifier: "fac_other").scoping { badge }

      assert_equal :inactive, plain.prc_eligibility
      assert_equal plain, scoped
    end
  end

  test "inside both scoping blocks at once the badge is the same as without" do
    with_tenant(TENANT) do
      record_exemption(status: "not_exempt")
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ])

      plain = badge
      scoped = exemptions.where(status: "exempt").scoping do
        decisions.where(eligible: true).scoping { badge }
      end

      assert_equal :inactive, plain.cost_sharing_exemption
      assert_equal :inactive, plain.prc_eligibility
      assert_equal plain, scoped
    end
  end

  test "inside CostSharingExemption.unscoped another tenant's exemption is not read" do
    with_tenant(OTHER_TENANT) { record_exemption(status: "exempt") }

    with_tenant(TENANT) do
      result = exemptions.unscoped { badge }

      assert_equal :unknown, result.cost_sharing_exemption
    end
  end

  test "inside CostSharingExemption.unscoped another tenant's later exemption does not supersede this tenant's finding" do
    with_tenant(TENANT) { record_exemption(status: "not_exempt") }
    with_tenant(OTHER_TENANT) { record_exemption(status: "exempt") }

    with_tenant(TENANT) do
      assert_equal :inactive, exemptions.unscoped { badge }.cost_sharing_exemption
    end
  end

  test "inside PrcEligibilityDecision.unscoped another tenant's decision is not read" do
    with_tenant(OTHER_TENANT) { record_decision(eligible: true) }

    with_tenant(TENANT) do
      result = decisions.unscoped { badge }

      assert_equal :unknown, result.prc_eligibility
      assert_nil result.prc_eligibility_checked_on
    end
  end

  test "inside PrcEligibilityDecision.unscoped another tenant's newer decision does not outrank this tenant's" do
    with_tenant(TENANT) do
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ], decided_at: Time.utc(2026, 6, 1, 9, 0, 0))
    end
    with_tenant(OTHER_TENANT) { record_decision(eligible: true, decided_at: Time.utc(2026, 6, 10, 9, 0, 0)) }

    with_tenant(TENANT) do
      result = decisions.unscoped { badge }

      assert_equal :inactive, result.prc_eligibility
      assert_equal Date.new(2026, 6, 1), result.prc_eligibility_checked_on
    end
  end

  test "inside both unscoped blocks another tenant's exemption and decision are not read" do
    with_tenant(OTHER_TENANT) do
      record_exemption
      record_decision
    end

    with_tenant(TENANT) do
      result = exemptions.unscoped { decisions.unscoped { badge } }

      assert_equal(
        { cost_sharing_exemption: :unknown, prc_eligibility: :unknown, prc_eligibility_checked_on: nil },
        result.to_h
      )
    end
  end

  test "inside CostSharingExemption.unscoped without a tenant context the badge raises MissingTenantContextError" do
    with_tenant(TENANT) do
      record_exemption
      record_decision
    end

    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_raises(Corvid::MissingTenantContextError) { exemptions.unscoped { badge } }
  end

  test "inside PrcEligibilityDecision.unscoped without a tenant context the badge raises MissingTenantContextError" do
    with_tenant(TENANT) do
      record_exemption
      record_decision
    end

    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_raises(Corvid::MissingTenantContextError) { decisions.unscoped { badge } }
  end

  test "inside both unscoped blocks without a tenant context the badge raises MissingTenantContextError" do
    with_tenant(TENANT) do
      record_exemption
      record_decision
    end

    assert_nil Corvid::TenantContext.current_tenant_identifier
    assert_raises(Corvid::MissingTenantContextError) do
      exemptions.unscoped { decisions.unscoped { badge } }
    end
  end

  # -- round 5 (build): blank tenant context, all_queries scoping -------------

  test "with a blank tenant context the badge raises MissingTenantContextError, also inside unscoped" do
    with_tenant(TENANT) do
      record_exemption
      record_decision
    end

    [ "", "   " ].each do |blank|
      with_tenant(blank) do
        assert_raises(Corvid::MissingTenantContextError) { badge }
        assert_raises(Corvid::MissingTenantContextError) { decisions.unscoped { badge } }
      end
    end
  end

  test "inside all_queries scoping blocks on both models the badge is the same as without" do
    with_tenant(TENANT) do
      record_exemption(status: "exempt")
      record_exemption(status: "not_exempt")
      record_decision(eligible: true, decided_at: Time.utc(2026, 6, 1, 9, 0, 0))
      record_decision(eligible: false, reason_codes: [ "not_enrolled" ], decided_at: Time.utc(2026, 6, 10, 9, 0, 0))

      plain = badge
      scoped = exemptions.where(status: "exempt").scoping(all_queries: true) do
        decisions.where(eligible: true).scoping(all_queries: true) { badge }
      end

      assert_equal :inactive, plain.cost_sharing_exemption
      assert_equal :inactive, plain.prc_eligibility
      assert_equal plain, scoped
    end
  end
end
