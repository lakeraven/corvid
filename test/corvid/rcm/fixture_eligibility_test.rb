# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "date"
require "corvid"
require "corvid/rcm"

# FixtureClearinghouseClient#check_eligibility: synthetic 271 answers keyed by
# member identifier. The rule under test throughout: unknown is never no.
# Only an explicit inactive answer is :inactive; anything else that is not a
# clean, in-window active answer is :undetermined.
class Corvid::Rcm::FixtureEligibilityTest < Minitest::Test
  FIXED_CLOCK = -> { Time.utc(2026, 9, 1, 12, 0, 0) }
  SERVICE_DATE = Date.new(2026, 6, 15)

  def setup
    @client = Corvid::Rcm::FixtureClearinghouseClient.new(clock: FIXED_CLOCK)
  end

  def inquiry(member_identifier, service_date: SERVICE_DATE, **overrides)
    Corvid::Rcm::EligibilityInquiry.new(
      patient_identifier: "PT-TOKEN-SYN-0001",
      payer_identifier: "PAYER-SYN-COMM",
      member_identifier: member_identifier,
      service_date: service_date,
      **overrides
    )
  end

  def check(member_identifier, **options)
    @client.check_eligibility(inquiry(member_identifier, **options))
  end

  def assert_undetermined(response, message = nil)
    assert_kind_of Corvid::Rcm::EligibilityResponse, response
    assert_equal :undetermined, response.outcome, message
    assert_predicate response, :undetermined?
    refute_predicate response, :active?
    refute_predicate response, :inactive?
  end

  # -- the answer shape ------------------------------------------------------

  def test_every_answer_is_a_typed_response_stamped_by_the_clock
    %w[MBR-ACTIVE-0001 MBR-INACTIVE-0002 MBR-AAA72-0004 MBR-NOT-ON-FILE].each do |member|
      response = check(member)

      assert_kind_of Corvid::Rcm::EligibilityResponse, response
      assert_equal Time.utc(2026, 9, 1, 12, 0, 0), response.as_of, member
    end
  end

  def test_the_check_is_deterministic
    other = Corvid::Rcm::FixtureClearinghouseClient.new(clock: FIXED_CLOCK)

    assert_equal check("MBR-ACTIVE-0001"), other.check_eligibility(inquiry("MBR-ACTIVE-0001"))
  end

  def test_something_that_is_not_an_inquiry_is_refused
    [ nil, "MBR-ACTIVE-0001", { member_identifier: "MBR-ACTIVE-0001" } ].each do |not_an_inquiry|
      assert_raises(ArgumentError) { @client.check_eligibility(not_an_inquiry) }
    end
  end

  def test_refusing_a_non_inquiry_does_not_leak_it
    member = "MBR-DISTINCT-4409"

    error = assert_raises(ArgumentError) { @client.check_eligibility(member) }
    refute_includes error.message, member
  end

  # -- active commercial -----------------------------------------------------

  def test_active_commercial_coverage_is_active
    response = check("MBR-ACTIVE-0001")

    assert_equal :active, response.outcome
    assert_predicate response, :active?
    assert_empty response.errors
    assert_equal "fixture-271-active-0001", response.raw_reference
    assert_equal 1, response.plans.size
  end

  def test_active_commercial_plan_is_typed_with_real_dates
    plan = check("MBR-ACTIVE-0001").plans.first

    assert_kind_of Corvid::Rcm::EligibilityPlan, plan
    assert_equal "PAYER-SYN-COMM", plan.payer_identifier
    assert_equal "Synthetic Commercial PPO", plan.plan_name
    assert_equal "GRP-SYN-0001", plan.group_number
    assert_equal Date.new(2026, 1, 1), plan.coverage_start
    assert_equal Date.new(2026, 12, 31), plan.coverage_end
    assert_instance_of Date, plan.coverage_start
    assert_instance_of Date, plan.coverage_end
  end

  def test_active_commercial_benefits_are_typed
    benefits = check("MBR-ACTIVE-0001").plans.first.benefits

    assert_equal 2, benefits.size
    benefits.each { |benefit| assert_kind_of Corvid::Rcm::EligibilityBenefit, benefit }

    active_coverage, deductible = benefits
    assert_equal({ service_type_code: "30", code: "1", coverage_level: "IND",
                   amount: nil, percent: nil, in_network: true }, active_coverage.to_h)
    assert_equal "30", deductible.service_type_code
    assert_equal "C", deductible.code
    assert_equal "IND", deductible.coverage_level
    assert_equal true, deductible.in_network
    assert_nil deductible.percent
  end

  def test_a_benefit_amount_is_a_decimal_not_a_float
    deductible = check("MBR-ACTIVE-0001").plans.first.benefits.last

    assert_instance_of BigDecimal, deductible.amount
    assert_equal BigDecimal("500.00"), deductible.amount
  end

  # -- inactive --------------------------------------------------------------

  def test_an_explicit_inactive_answer_is_inactive
    response = check("MBR-INACTIVE-0002")

    assert_equal :inactive, response.outcome
    assert_predicate response, :inactive?
    refute_predicate response, :active?
    refute_predicate response, :undetermined?
    assert_empty response.errors
  end

  def test_the_inactive_plan_keeps_its_dates
    plan = check("MBR-INACTIVE-0002").plans.first

    assert_equal "PAYER-SYN-COMM", plan.payer_identifier
    assert_equal Date.new(2025, 1, 1), plan.coverage_start
    assert_equal Date.new(2025, 12, 31), plan.coverage_end
  end

  # The plan on file runs 2025-01-01..2025-12-31. "Inactive" is a no only for
  # a date that plan does not cover.
  def test_inactive_is_inactive_only_outside_the_plans_own_window
    [ Date.new(2026, 6, 15), Date.new(2030, 1, 1) ].each do |service_date|
      response = check("MBR-INACTIVE-0002", service_date: service_date)

      assert_equal :inactive, response.outcome, "service date #{service_date.inspect}"
    end
  end

  def test_inactive_contradicted_by_its_own_plan_window_is_undetermined
    response = check("MBR-INACTIVE-0002", service_date: Date.new(2025, 6, 15))

    assert_undetermined response, "an inactive flag next to a plan covering the date is not a no"
    assert_equal 1, response.plans.size
  end

  def test_inactive_with_no_service_date_is_undetermined
    assert_undetermined check("MBR-INACTIVE-0002", service_date: nil), "a no with no date is not a no"
  end

  # -- active Medicaid, open-ended -------------------------------------------

  def test_open_ended_medicaid_is_active_with_no_end_date
    response = check("MBR-MEDICAID-0003", payer_identifier: "PAYER-SYN-MCD")
    plan = response.plans.first

    assert_equal :active, response.outcome
    assert_empty response.errors
    assert_equal "PAYER-SYN-MCD", plan.payer_identifier
    assert_equal "Synthetic State Medicaid", plan.plan_name
    assert_equal Date.new(2026, 1, 1), plan.coverage_start
    assert_same Corvid::Rcm::EligibilityDates::OPEN_ENDED, plan.coverage_end,
                "a 9999 end date is open-ended, never a real date"
  end

  def test_open_ended_coverage_is_active_far_in_the_future
    response = check("MBR-MEDICAID-0003", payer_identifier: "PAYER-SYN-MCD", service_date: Date.new(2040, 1, 1))

    assert_equal :active, response.outcome
  end

  def test_open_ended_coverage_still_has_a_start
    response = check("MBR-MEDICAID-0003", payer_identifier: "PAYER-SYN-MCD", service_date: Date.new(2025, 12, 31))

    assert_undetermined response, "before the start of open-ended coverage"
  end

  # -- AAA errors ------------------------------------------------------------

  def test_aaa_72_invalid_member_is_undetermined_with_the_error
    response = check("MBR-AAA72-0004")
    error = response.errors.first

    assert_undetermined response
    assert_empty response.plans
    assert_equal 1, response.errors.size
    assert_kind_of Corvid::Rcm::EligibilityError, error
    assert_equal "72", error.code
    assert_equal "Invalid/Missing Subscriber/Insured ID", error.description
    assert_equal "C", error.followup_action
    assert_predicate error.classification, :correctable_input?
  end

  def test_aaa_42_payer_unavailable_is_undetermined_with_the_error
    response = check("MBR-AAA42-0005")
    error = response.errors.first

    assert_undetermined response
    assert_equal 1, response.errors.size
    assert_equal "42", error.code
    assert_equal "Unable to Respond at Current Time", error.description
    assert_equal "R", error.followup_action
    assert_predicate error.classification, :retryable?
  end

  def test_an_unmapped_aaa_code_is_undetermined
    response = check("MBR-AAAZZ-0006")

    assert_undetermined response
    assert_equal "ZZ", response.errors.first.code
    assert_predicate response.errors.first.classification, :unmapped?
  end

  def test_an_error_alongside_active_coverage_is_never_coverage
    response = check("MBR-AAA-ACTIVE-0007")

    assert_undetermined response, "an AAA error next to an active flag must not confer coverage"
    assert_equal [ "42" ], response.errors.map(&:code)
  end

  # -- malformed or incomplete answers ---------------------------------------

  def test_an_unreadable_plan_date_is_undetermined_not_a_crash
    response = check("MBR-BADDATE-0008")

    assert_undetermined response
    assert_empty response.plans
  end

  def test_a_plan_without_a_coverage_answer_is_undetermined
    assert_undetermined check("MBR-NOCOVERAGE-0009")
  end

  def test_an_unrecognised_coverage_answer_is_undetermined
    assert_undetermined check("MBR-ODDCOVERAGE-0010")
  end

  def test_active_without_any_plan_is_undetermined
    assert_undetermined check("MBR-NOPLAN-0011")
  end

  # -- unknown members -------------------------------------------------------

  def test_an_unknown_member_is_undetermined_never_inactive
    response = check("MBR-NOT-ON-FILE")

    assert_undetermined response
    assert_empty response.plans
    assert_empty response.errors
    assert_equal Time.utc(2026, 9, 1, 12, 0, 0), response.as_of
  end

  def test_no_member_identifier_is_undetermined
    response = check(nil)

    assert_undetermined response
    assert_empty response.plans
    assert_empty response.errors
  end

  def test_member_identifiers_match_exactly
    [ "mbr-active-0001", " MBR-ACTIVE-0001", "MBR-ACTIVE-0001 ", "MBR-ACTIVE-000", "" ].each do |near_miss|
      assert_undetermined check(near_miss), "#{near_miss.inspect} must not borrow another member's coverage"
    end
  end

  # -- service-date window (fail closed) -------------------------------------

  def test_the_coverage_window_is_inclusive_at_both_ends
    assert_equal :active, check("MBR-ACTIVE-0001", service_date: Date.new(2026, 1, 1)).outcome
    assert_equal :active, check("MBR-ACTIVE-0001", service_date: Date.new(2026, 12, 31)).outcome
  end

  def test_a_service_date_after_the_window_is_undetermined_not_inactive
    response = check("MBR-ACTIVE-0001", service_date: Date.new(2027, 2, 1))

    assert_undetermined response, "active on the fixture says nothing about a later date"
  end

  def test_a_service_date_before_the_window_is_undetermined_not_inactive
    response = check("MBR-ACTIVE-0001", service_date: Date.new(2025, 12, 31))

    assert_undetermined response, "active on the fixture says nothing about an earlier date"
  end

  def test_no_service_date_is_undetermined
    assert_undetermined check("MBR-ACTIVE-0001", service_date: nil)
  end

  # -- the payer asked about (fail closed) -----------------------------------

  def test_active_coverage_with_another_payer_is_undetermined
    response = check("MBR-ACTIVE-0001", payer_identifier: "PAYER-SYN-MCD")

    assert_undetermined response, "another payer's plan must not answer for the payer asked about"
    assert_equal [ "PAYER-SYN-COMM" ], response.plans.map(&:payer_identifier), "the plans are still returned"
  end

  def test_inactive_coverage_with_another_payer_is_undetermined
    response = check("MBR-INACTIVE-0002", payer_identifier: "PAYER-SYN-MCD")

    assert_undetermined response, "another payer's lapsed plan is not a no from the payer asked about"
    assert_equal [ "PAYER-SYN-COMM" ], response.plans.map(&:payer_identifier), "the plans are still returned"
  end

  # -- a service date is a Date, not a moment --------------------------------

  def test_a_date_time_or_time_is_not_a_service_date
    [
      DateTime.new(2025, 12, 31, 23, 0, 0, "-05:00"),
      DateTime.new(2026, 6, 15, 12, 0, 0),
      Time.utc(2026, 6, 15)
    ].each do |moment|
      assert_undetermined check("MBR-ACTIVE-0001", service_date: moment), "#{moment.class} #{moment.inspect}"
    end
  end

  # -- inactive is only "after the end" --------------------------------------

  def test_inactive_before_the_plans_start_is_undetermined
    response = check("MBR-INACTIVE-0002", service_date: Date.new(2019, 1, 1))

    assert_undetermined response, "a plan that lapsed in 2025 says nothing about 2019"
  end

  # -- a response shares nothing mutable with the table ----------------------

  def response_strings(response)
    plan_strings = response.plans.flat_map do |plan|
      [ plan.payer_identifier, plan.plan_name, plan.group_number ] +
        plan.benefits.flat_map { |benefit| [ benefit.service_type_code, benefit.code, benefit.coverage_level ] }
    end
    error_strings = response.errors.flat_map { |error| [ error.code, error.description, error.followup_action ] }

    ([ response.raw_reference ] + plan_strings + error_strings).compact
  end

  def test_every_string_in_a_response_is_frozen
    {
      "MBR-ACTIVE-0001" => "PAYER-SYN-COMM", "MBR-INACTIVE-0002" => "PAYER-SYN-COMM",
      "MBR-MEDICAID-0003" => "PAYER-SYN-MCD", "MBR-AAA72-0004" => "PAYER-SYN-COMM",
      "MBR-AAA42-0005" => "PAYER-SYN-COMM"
    }.each do |member, payer|
      strings = response_strings(check(member, payer_identifier: payer))

      refute_empty strings, member
      strings.each do |string|
        assert_kind_of String, string
        assert_predicate string, :frozen?, "#{member}: #{string.inspect} can be rewritten by a caller"
      end
    end
  end

  def test_a_returned_plans_payer_cannot_be_rewritten
    response = check("MBR-ACTIVE-0001", payer_identifier: "PAYER-SYN-COMM")

    assert_equal :active, response.outcome
    assert_raises(FrozenError) { response.plans.first.payer_identifier.replace("PAYER-SYN-MCD") }
    assert_undetermined check("MBR-ACTIVE-0001", payer_identifier: "PAYER-SYN-MCD")
    assert_equal :active, check("MBR-ACTIVE-0001", payer_identifier: "PAYER-SYN-COMM").outcome
  end

  # The harm itself, whether or not the write raises: one caller's response
  # must not move a member's coverage to another payer on the same client.
  def test_rewriting_a_response_does_not_change_the_clients_later_answers
    response = check("MBR-ACTIVE-0001", payer_identifier: "PAYER-SYN-COMM")

    begin
      response.plans.first.payer_identifier.replace("PAYER-SYN-MCD")
    rescue FrozenError
      nil
    end

    assert_undetermined check("MBR-ACTIVE-0001", payer_identifier: "PAYER-SYN-MCD"),
                        "a rewritten response must not confer coverage with another payer"
    assert_equal :active, check("MBR-ACTIVE-0001", payer_identifier: "PAYER-SYN-COMM").outcome
  end

  # -- no regression on the existing seam ------------------------------------

  def test_the_fixture_client_is_still_a_clearinghouse_client
    assert_kind_of Corvid::Rcm::ClearinghouseClient, @client
    assert_respond_to @client, :check_eligibility
    assert_respond_to @client, :submit_claim
    assert_respond_to @client, :fetch_remittances
  end
end
