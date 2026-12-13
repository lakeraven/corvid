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

  # A second synthetic payer, whose plan lapsed before the service date.
  OTHER_PAYER = "PAYER-SYN-OTHER"
  OTHER_PAYER_LAPSED_PLAN = {
    "payer_identifier" => OTHER_PAYER, "coverage_start" => "20240101", "coverage_end" => "20241231"
  }.freeze

  # The fixture client with an injected raw document (what YAML.safe_load_file
  # returns), so the failure paths can be reached without editing the shipped
  # data.
  class TableClient < Corvid::Rcm::FixtureClearinghouseClient
    def initialize(document)
      super(clock: FIXED_CLOCK)
      @document = document
    end

    private

    def eligibility_document
      @document
    end
  end

  def inquiry(member_identifier, payer_identifier: "PAYER-SYN-COMM", service_date: Date.new(2026, 6, 15))
    Corvid::Rcm::EligibilityInquiry.new(patient_identifier: "PT-TOKEN-SYN-0001", payer_identifier: payer_identifier,
                                       member_identifier: member_identifier, service_date: service_date)
  end

  def check(entry, **options)
    table = { "MBR-SYN-X" => entry }
    TableClient.new({ "members" => table }).check_eligibility(inquiry("MBR-SYN-X", **options))
  end

  # Asks a client built on a raw document for a member the SHIPPED table
  # answers :active, so an ignored injection cannot pass as :undetermined.
  def check_document(document)
    TableClient.new(document).check_eligibility(inquiry("MBR-ACTIVE-0001"))
  end

  def active_entry(**overrides)
    { "coverage" => "active", "plans" => [ IN_WINDOW_PLAN ] }.merge(overrides)
  end

  def inactive_entry(**overrides)
    lapsed = IN_WINDOW_PLAN.merge("coverage_start" => "20250101", "coverage_end" => "20251231")
    { "coverage" => "inactive", "plans" => [ lapsed ] }.merge(overrides)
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

  # -- a plan's end date: only a 9999 year means open-ended ------------------

  def test_a_9999_end_date_is_the_only_open_ended_coverage
    response = check(active_entry("plans" => [ IN_WINDOW_PLAN.merge("coverage_end" => "99991231") ]))

    assert_equal :active, response.outcome
    assert_nil response.plans.first.coverage_end
  end

  def test_a_plan_with_no_end_date_is_unreadable_not_open_ended
    {
      "no coverage_end key" => IN_WINDOW_PLAN.except("coverage_end"),
      "nil coverage_end" => IN_WINDOW_PLAN.merge("coverage_end" => nil),
      "blank coverage_end" => IN_WINDOW_PLAN.merge("coverage_end" => "")
    }.each do |label, plan|
      response = check(active_entry("plans" => [ plan ]))

      assert_equal :undetermined, response.outcome, "#{label}: a missing end date must not confer coverage"
      assert_empty response.plans, label
    end
  end

  def test_one_plan_with_no_end_date_spoils_the_whole_answer
    response = check(active_entry("plans" => [ IN_WINDOW_PLAN, IN_WINDOW_PLAN.except("coverage_end") ]))

    assert_equal :undetermined, response.outcome
    assert_empty response.plans
  end

  def test_a_plan_with_a_blank_payer_is_unreadable
    response = check(active_entry("plans" => [ IN_WINDOW_PLAN.merge("payer_identifier" => "") ]))

    assert_equal :undetermined, response.outcome
    assert_empty response.plans
  end

  # -- only the payer asked about decides ------------------------------------

  def test_the_asked_payers_covering_plan_is_active_beside_another_payers_plan
    response = check(active_entry("plans" => [ IN_WINDOW_PLAN, OTHER_PAYER_LAPSED_PLAN ]))

    assert_equal :active, response.outcome
    assert_equal [ "PAYER-SYN-COMM", OTHER_PAYER ], response.plans.map(&:payer_identifier)
  end

  def test_another_payers_covering_plan_does_not_answer_for_the_payer_asked_about
    response = check(active_entry("plans" => [ IN_WINDOW_PLAN, OTHER_PAYER_LAPSED_PLAN ]),
                     payer_identifier: OTHER_PAYER)

    assert_equal :undetermined, response.outcome, "PAYER-SYN-COMM's window must not cover for #{OTHER_PAYER}"
    assert_equal [ "PAYER-SYN-COMM", OTHER_PAYER ], response.plans.map(&:payer_identifier),
                 "other payers' plans are still returned"
  end

  def test_payer_identifiers_match_exactly
    [ "payer-syn-comm", " PAYER-SYN-COMM", "PAYER-SYN-COMM ", "PAYER-SYN-COM" ].each do |near_miss|
      response = check(active_entry, payer_identifier: near_miss)

      assert_equal :undetermined, response.outcome, "#{near_miss.inspect} must not borrow another payer's plan"
    end
  end

  # -- inactive is a no only when the answer's own data agrees ---------------

  def test_inactive_with_a_matching_plan_that_does_not_cover_the_date_is_inactive
    assert_equal :inactive, check(inactive_entry).outcome
  end

  def test_inactive_with_no_plans_is_undetermined
    [ inactive_entry("plans" => []), inactive_entry.except("plans") ].each do |entry|
      assert_equal :undetermined, check(entry).outcome, entry.inspect
    end
  end

  def test_inactive_with_a_matching_plan_covering_the_date_is_undetermined
    assert_equal :undetermined, check(inactive_entry("plans" => [ IN_WINDOW_PLAN ])).outcome
  end

  def test_inactive_with_only_another_payers_plan_is_undetermined
    assert_equal :undetermined, check(inactive_entry("plans" => [ OTHER_PAYER_LAPSED_PLAN ])).outcome
  end

  # A plan with an unknown start has an unknown window, so it cannot show the
  # date is not covered.
  def test_inactive_whose_only_counting_plan_has_no_start_is_undetermined
    {
      "no coverage_start key" => { "payer_identifier" => "PAYER-SYN-COMM", "coverage_end" => "20251231" },
      "blank coverage_start" => { "payer_identifier" => "PAYER-SYN-COMM", "coverage_start" => "",
                                  "coverage_end" => "20251231" }
    }.each do |label, plan|
      response = check(inactive_entry("plans" => [ plan ]), service_date: Date.new(2026, 6, 15))

      assert_equal :undetermined, response.outcome, "#{label}: an unknown window is not a no"
    end
  end

  # -- a table that is not a table -------------------------------------------

  def test_the_injected_document_replaces_the_shipped_table
    document = { "members" => { "MBR-ACTIVE-0001" => { "coverage" => "inactive", "plans" => [
      IN_WINDOW_PLAN.merge("coverage_start" => "20250101", "coverage_end" => "20251231")
    ] } } }

    assert_equal :inactive, check_document(document).outcome
  end

  def test_a_document_that_is_not_a_mapping_is_undetermined_not_a_crash
    [ [ { "MBR-ACTIVE-0001" => active_entry } ], [], nil, "members", 1 ].each do |document|
      response = check_document(document)

      assert_equal :undetermined, response.outcome, document.inspect
      assert_empty response.plans
      assert_empty response.errors
    end
  end

  def test_members_that_is_not_a_mapping_is_undetermined_not_a_crash
    [ { "members" => nil }, {}, { "members" => [ active_entry ] }, { "members" => "MBR-ACTIVE-0001" } ].each do |document|
      response = check_document(document)

      assert_equal :undetermined, response.outcome, document.inspect
      assert_empty response.plans
      assert_empty response.errors
    end
  end
end
