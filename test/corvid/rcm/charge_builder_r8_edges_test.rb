# frozen_string_literal: true

require "minitest/autorun"
require "corvid/rcm/charge_builder"
require_relative "fhir_encounter_factory"

# Round 8 (continue) edges beside the spec tests. Synthetic fixtures only.
class Corvid::Rcm::ChargeBuilderR8EdgesTest < Minitest::Test
  Factory = Corvid::Rcm::FhirEncounterFactory
  Builder = Corvid::Rcm::ChargeBuilder

  def build_visit(enc, reasons: [ "c1" ], coverage: Factory.coverage)
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90837",
                             reason_condition_ids: reasons)
    Builder.build(encounter: enc, procedures: [ proc ],
                  conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ],
                  coverage: coverage, price_list: Factory.flat_price)
  end

  def problem_tuples(charge_set)
    charge_set.problems.map { |p| [ p.code, p.reference ] }
  end

  # Two payors, one not a Hash: still more than one payor, so ambiguous.
  def test_two_payors_with_one_unreadable_are_ambiguous
    payors = [ { "reference" => "Organization/org-payer-synth-2", "identifier" => { "value" => "PAYER-SYNTH-02" } },
               "Organization/org-payer-synth-3" ]
    charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(id: "cov-edge", payor: payors))

    assert_nil charge_set.coverage.payer_identifier
    assert_equal [ [ :coverage_payer_ambiguous, "Coverage/cov-edge" ] ], problem_tuples(charge_set)
    refute_includes charge_set.inspect, "PAYER-SYNTH-02"
  end

  # A status problem outranks the payor: a coverage not used reports no payor problem.
  def test_cancelled_coverage_with_two_payors_reports_only_not_active
    payors = [ { "reference" => "Organization/org-payer-synth-2", "identifier" => { "value" => "PAYER-SYNTH-02" } },
               { "reference" => "Organization/org-payer-synth-3", "identifier" => { "value" => "PAYER-SYNTH-03" } } ]
    coverage = Factory.coverage(id: "cov-edge", status: "cancelled", payor: payors)
    charge_set = build_visit(Factory.encounter, coverage: coverage)

    assert_nil charge_set.coverage
    assert_equal 1, charge_set.lines.length
    assert_equal [ [ :coverage_not_active, "Coverage/cov-edge" ] ], problem_tuples(charge_set)
  end

  # The status problem is reported even when no line is built.
  def test_unfinished_encounter_still_reports_the_coverage_status
    charge_set = build_visit(Factory.encounter(status: "in-progress"),
                             coverage: Factory.coverage(id: "cov-edge", status: "draft"))

    assert_empty charge_set.lines
    assert_equal [ [ :encounter_not_finished, nil ], [ :coverage_not_active, "Coverage/cov-edge" ] ],
                 problem_tuples(charge_set)
  end

  # A lone ranked entry other than 1 is no principal, and is not promoted.
  def test_single_entry_of_rank_2_states_no_principal
    enc = Factory.encounter(diagnosis: [ Factory.encounter_diagnosis_ref("c1", rank: 2) ])
    charge_set = build_visit(enc, reasons: [])

    assert_empty charge_set.lines
    assert_equal [ [ :diagnosis_principal_missing, "Encounter/enc-synth-1" ], [ :no_diagnosis, "Procedure/p1" ] ],
                 problem_tuples(charge_set)
  end
end
