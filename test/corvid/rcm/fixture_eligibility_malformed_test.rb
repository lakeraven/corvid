# frozen_string_literal: true

require "minitest/autorun"
require "date"
require "corvid"
require "corvid/rcm"

# Malformed 271 entries the shipped fixture table does not contain. Each must
# be :undetermined, never a crash and never coverage. All data is synthetic.
class Corvid::Rcm::FixtureEligibilityMalformedTest < Minitest::Test
  FIXED_CLOCK = -> { Time.utc(2026, 9, 1, 12, 0, 0) }

  IN_WINDOW_PLAN = {
    "payer_identifier" => "PAYER-SYN-COMM", "coverage_start" => "20260101", "coverage_end" => "20261231"
  }.freeze

  # The fixture client with an injected table, so the failure paths can be
  # reached without editing the shipped data.
  class TableClient < Corvid::Rcm::FixtureClearinghouseClient
    def initialize(members)
      super(clock: FIXED_CLOCK)
      @members = members
    end

    private

    def eligibility_table
      @members
    end
  end

  def check(entry)
    client = TableClient.new("MBR-SYN-X" => entry)
    client.check_eligibility(
      Corvid::Rcm::EligibilityInquiry.new(patient_identifier: "PT-TOKEN-SYN-0001", payer_identifier: "PAYER-SYN-COMM",
                                         member_identifier: "MBR-SYN-X", service_date: Date.new(2026, 6, 15))
    )
  end

  def active_entry(**overrides)
    { "coverage" => "active", "plans" => [ IN_WINDOW_PLAN ] }.merge(overrides)
  end

  def test_the_injected_table_answers_active_for_a_clean_entry
    assert_equal :active, check(active_entry).outcome
  end

  def test_an_entry_that_is_not_a_mapping_is_undetermined
    [ nil, "active", [ "active" ], 1 ].each do |entry|
      assert_equal :undetermined, check(entry).outcome, entry.inspect
    end
  end

  def test_an_unreadable_aaa_list_is_undetermined
    [ "42", [ "42" ], [ { "description" => "no code" } ], [ { "code" => 42 } ] ].each do |aaa|
      response = check(active_entry("aaa_errors" => aaa))

      assert_equal :undetermined, response.outcome, aaa.inspect
      assert_empty response.plans
    end
  end

  def test_an_unreadable_plan_is_undetermined_with_no_plans
    [
      "not a list",
      [ "not a mapping" ],
      [ IN_WINDOW_PLAN.except("payer_identifier") ],
      [ IN_WINDOW_PLAN.merge("coverage_end" => "2026/12/31") ],
      [ IN_WINDOW_PLAN.merge("coverage_start" => 20_260_101) ],
      [ IN_WINDOW_PLAN.merge("benefits" => [ { "amount" => 500.0 } ]) ],
      [ IN_WINDOW_PLAN.merge("benefits" => [ { "amount" => "five hundred" } ]) ],
      [ IN_WINDOW_PLAN.merge("benefits" => [ { "in_network" => "yes" } ]) ]
    ].each do |plans|
      response = check(active_entry("plans" => plans))

      assert_equal :undetermined, response.outcome, plans.inspect
      assert_empty response.plans
    end
  end

  def test_a_plan_without_a_start_covers_no_date
    assert_equal :undetermined, check(active_entry("plans" => [ IN_WINDOW_PLAN.except("coverage_start") ])).outcome
  end

  def test_coverage_must_be_exactly_active
    [ "Active", "ACTIVE", " active", true, :active ].each do |coverage|
      assert_equal :undetermined, check(active_entry("coverage" => coverage)).outcome, coverage.inspect
    end
  end

  def test_one_covering_plan_among_several_is_active
    expired = IN_WINDOW_PLAN.merge("coverage_start" => "20240101", "coverage_end" => "20241231")

    assert_equal :active, check(active_entry("plans" => [ expired, IN_WINDOW_PLAN ])).outcome
  end
end
