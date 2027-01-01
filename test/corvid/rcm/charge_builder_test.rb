# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "corvid/rcm/charge_builder"
require_relative "fhir_encounter_factory"

class Corvid::Rcm::ChargeBuilderTest < Minitest::Test
  Factory = Corvid::Rcm::FhirEncounterFactory
  Builder = Corvid::Rcm::ChargeBuilder

  def build(encounter:, procedures: [], conditions: [], coverage: Factory.coverage, price_list: Factory.flat_price)
    Builder.build(
      encounter: encounter,
      procedures: procedures,
      conditions: conditions,
      coverage: coverage,
      price_list: price_list
    )
  end

  def problem_codes(charge_set)
    charge_set.problems.map(&:code)
  end

  def assert_single_problem(charge_set, code, reference: nil)
    assert_equal 1, charge_set.problems.length, charge_set.problems.inspect
    problem = charge_set.problems.first
    assert_equal code, problem.code
    if reference.nil?
      assert_nil problem.reference
    else
      assert_equal reference, problem.reference
    end
  end

  def assert_problems_include(charge_set, code, reference: nil)
    match = charge_set.problems.find do |problem|
      problem.code == code && (reference.nil? || problem.reference == reference)
    end
    refute_nil match, "expected #{code.inspect} #{reference.inspect} in #{charge_set.problems.inspect}"
  end

  def refute_problems_include(charge_set, code, reference: nil)
    charge_set.problems.each do |problem|
      next unless problem.code == code
      next unless reference.nil? || problem.reference == reference

      flunk("unexpected #{code.inspect} #{reference.inspect} in #{charge_set.problems.inspect}")
    end
  end

  def diagnosis_tuples(charge_set)
    charge_set.diagnoses.map { |d| [ d.sequence, d.code ] }
  end

  def problem_tuples(charge_set)
    charge_set.problems.map { |p| [ p.code, p.reference ] }
  end

  def assert_diagnoses_exact(charge_set, expected)
    assert_equal expected, diagnosis_tuples(charge_set), charge_set.diagnoses.inspect
  end

  def assert_problems_exact(charge_set, expected)
    assert_equal expected, problem_tuples(charge_set), charge_set.problems.inspect
  end

  def refute_price_list_called
    ->(_code, _modifiers) { flunk("price_list must not be called") }
  end

  # One completed 90837 "p1" whose reason is condition "c1" (F41.1).
  def build_visit(enc, **options)
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90837",
                             reason_condition_ids: [ "c1" ])
    build(encounter: enc, procedures: [ proc ],
          conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ], **options)
  end

  def assert_modality_unknown(charge_set, label = nil)
    assert_empty charge_set.lines, "expected no line: #{label}"
    assert_empty charge_set.diagnoses, "expected no diagnosis: #{label}"
    assert_equal [ [ :encounter_modality_unknown, nil ] ], problem_tuples(charge_set), label
  end

  def assert_single_line(charge_set, modality:, place_of_service:, modifiers:)
    assert_equal 1, charge_set.lines.length, charge_set.problems.inspect
    line = charge_set.lines.first
    assert_equal modality, line.encounter_modality
    assert_equal place_of_service, line.place_of_service
    assert_equal modifiers, line.modifiers
    assert_empty charge_set.problems
  end

  # -- value object contracts -------------------------------------------------

  def test_charge_set_charge_problem_and_nested_collections_are_frozen
    enc = Factory.encounter
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834")
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ cond ],
      price_list: Factory.flat_price(BigDecimal("120.00"))
    )

    assert charge_set.frozen?
    assert charge_set.lines.frozen?
    assert charge_set.diagnoses.frozen?
    assert charge_set.problems.frozen?
    charge_set.problems.each { |problem| assert problem.frozen? }
  end

  # -- encounter gate ---------------------------------------------------------

  def test_non_finished_encounter_yields_encounter_not_finished_and_skips_price_list
    enc = Factory.encounter(status: "in-progress")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834")

    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ],
      price_list: refute_price_list_called
    )

    assert_equal "Encounter/enc-synth-1", charge_set.encounter_reference
    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_single_problem(charge_set, :encounter_not_finished)
  end

  def test_planned_or_nil_encounter_status_also_fails_the_gate
    [ "planned", nil ].each do |status|
      enc = Factory.encounter(status: status)
      charge_set = build(encounter: enc, price_list: refute_price_list_called)

      assert_empty charge_set.lines
      assert_single_problem(charge_set, :encounter_not_finished)
    end
  end

  def test_unfinished_encounter_acceptance_scenario
    enc = Factory.encounter(status: "in-progress")
    charge_set = build(
      encounter: enc,
      procedures: [ Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90837") ],
      price_list: refute_price_list_called
    )

    assert_empty charge_set.lines
    assert_equal [ :encounter_not_finished ], problem_codes(charge_set)
  end

  # -- encounter modality -----------------------------------------------------

  def test_unknown_or_missing_encounter_class_fails_closed
    enc = Factory.encounter(class_code: "IMP")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834")
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )

    assert_empty charge_set.lines
    assert_single_problem(charge_set, :encounter_modality_unknown)
  end

  def test_in_person_90834_acceptance_scenario
    enc = Factory.encounter(class_code: "AMB")
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(
      id: "p1", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "c1" ]
    )
    amount = BigDecimal("135.00")
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ cond ],
      price_list: Factory.flat_price(amount)
    )

    assert_empty charge_set.problems
    assert_equal 1, charge_set.lines.length
    line = charge_set.lines.first
    assert_equal 1, line.sequence
    assert_equal "90834", line.procedure_code
    assert_equal [], line.modifiers
    assert_equal "11", line.place_of_service
    assert_equal :in_person, line.encounter_modality
    assert_equal Factory::SERVICE_DATE, line.serviced_date
    assert_equal amount, line.billed_amount
    assert_equal "USD", line.currency
    assert_equal 1, line.units
    assert_equal [ 1 ], line.diagnosis_sequences
    refute line.telehealth?
    assert_equal Factory::RENDERING_NPI, charge_set.rendering_provider_npi
  end

  def test_telehealth_video_90837_at_home_acceptance_scenario
    enc = Factory.encounter(class_code: "VR", at_home: true, video_type: true)
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90837",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])

    line = charge_set.lines.first
    assert_equal "10", line.place_of_service
    assert_equal [ "95" ], line.modifiers
    assert_equal :telehealth_patient_home, line.encounter_modality
    assert line.telehealth?
    refute_includes line.modifiers, "93"
  end

  def test_telehealth_video_not_at_home_uses_pos_02
    enc = Factory.encounter(class_code: "VR", video_type: true, location_physical_type: "ro")
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90837",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])

    line = charge_set.lines.first
    assert_equal "02", line.place_of_service
    assert_equal [ "95" ], line.modifiers
    assert_equal :telehealth_other, line.encounter_modality
  end

  def test_audio_only_uses_payer_modifier_at_home_acceptance_scenario
    enc = Factory.encounter(class_code: "VR", at_home: true, audio_only_type: true)
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90837",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ cond ],
      coverage: Factory.coverage(audio_only_modifier: "FQ")
    )

    line = charge_set.lines.first
    assert_equal :audio_only, line.encounter_modality
    assert_equal "10", line.place_of_service
    assert_equal [ "FQ" ], line.modifiers
    refute_includes line.modifiers, "95"
  end

  def test_group_90853_in_person_acceptance_scenario
    enc = Factory.encounter(class_code: "AMB")
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90853",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])

    line = charge_set.lines.first
    assert_equal "90853", line.procedure_code
    assert_equal :in_person, line.encounter_modality
    assert_equal "11", line.place_of_service
  end

  # -- procedures -------------------------------------------------------------

  def test_procedure_for_another_encounter_is_a_problem_not_a_line
    enc = Factory.encounter
    proc = Factory.procedure(id: "p-wrong", encounter_id: "other-enc", code: "90834")
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )

    assert_empty charge_set.lines
    assert_single_problem(charge_set, :procedure_not_in_encounter, reference: "Procedure/p-wrong")
  end

  def test_incomplete_procedure_yields_procedure_not_completed
    enc = Factory.encounter
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834", status: "in-progress")
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )

    assert_empty charge_set.lines
    assert_single_problem(charge_set, :procedure_not_completed, reference: "Procedure/p1")
  end

  def test_unknown_procedure_code_acceptance_scenario
    enc = Factory.encounter
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90999")
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )

    assert_empty charge_set.lines
    assert_single_problem(charge_set, :code_not_in_charge_set, reference: "Procedure/p1")
  end

  def test_serviced_date_uses_calendar_date_from_offset_datetime
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(
      id: "p1", encounter_id: enc.fetch("id"), code: "90834",
      performed_at: "2026-08-15T23:30:00-07:00",
      reason_condition_ids: [ "c1" ]
    )
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])

    assert_equal Date.new(2026, 8, 15), charge_set.lines.first.serviced_date
  end

  def test_missing_serviced_date_yields_serviced_date_missing
    enc = Factory.encounter
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             performed_at: nil)
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )

    assert_empty charge_set.lines
    assert_single_problem(charge_set, :serviced_date_missing, reference: "Procedure/p1")
  end

  def test_documented_minutes_from_performed_period
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(
      id: "p1", encounter_id: enc.fetch("id"), code: "90837",
      performed_at: "2026-08-15T14:00:00-07:00",
      performed_end: "2026-08-15T14:53:00-07:00",
      reason_condition_ids: [ "c1" ]
    )
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])

    assert_equal 53, charge_set.lines.first.documented_minutes
    assert_equal 1, charge_set.lines.first.units
  end

  def test_billable_procedures_receive_sequential_line_numbers
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    p1 = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                           reason_condition_ids: [ "c1" ])
    p2 = Factory.procedure(id: "p2", encounter_id: enc.fetch("id"), code: "90837",
                           reason_condition_ids: [ "c1" ])
    charge_set = build(encounter: enc, procedures: [ p1, p2 ], conditions: [ c1 ])

    assert_equal [ 1, 2 ], charge_set.lines.map(&:sequence)
  end

  # -- pricing ----------------------------------------------------------------

  def test_missing_price_acceptance_scenario
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ cond ],
      price_list: ->(_code, _modifiers) { nil }
    )

    assert_empty charge_set.lines
    assert_single_problem(charge_set, :no_price, reference: "Procedure/p1")
  end

  # Chair decision (#748): an unusable price is :no_price, never :invalid_price
  # and never a line billed at 0.
  def test_invalid_price_types_yield_no_price_without_a_line
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c1" ])

    [
      150.0, -BigDecimal("1"), BigDecimal("NaN"), "150.00",
      BigDecimal("0"), 0, BigDecimal("Infinity")
    ].each do |bad_amount|
      charge_set = build(
        encounter: enc,
        procedures: [ proc ],
        conditions: [ cond ],
        price_list: ->(_code, _modifiers) { bad_amount }
      )
      assert_empty charge_set.lines, "expected no line for #{bad_amount.inspect}"
      assert_empty charge_set.diagnoses, "expected no diagnosis for #{bad_amount.inspect}"
      assert_equal [ [ :no_price, "Procedure/p1" ] ], problem_tuples(charge_set),
                   "expected only :no_price for #{bad_amount.inspect}"
    end
  end

  def test_positive_bigdecimal_price_builds_the_exact_amount
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ cond ],
      price_list: ->(_code, _modifiers) { BigDecimal("150.00") }
    )

    assert_equal 1, charge_set.lines.length
    assert_kind_of BigDecimal, charge_set.lines.first.billed_amount
    assert_equal BigDecimal("150.00"), charge_set.lines.first.billed_amount
    assert_empty charge_set.problems
  end

  def test_price_list_receives_procedure_code_and_line_modifiers
    enc = Factory.encounter(class_code: "VR", at_home: true, video_type: true)
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90837",
                             reason_condition_ids: [ "c1" ])
    seen = []
    price_list = lambda do |code, modifiers|
      seen << [ code, modifiers ]
      BigDecimal("200.00")
    end
    build(encounter: enc, procedures: [ proc ], conditions: [ cond ], price_list: price_list)

    assert_equal [ [ "90837", [ "95" ] ] ], seen
  end

  # -- rendering provider -----------------------------------------------------

  def test_rendering_provider_missing_still_builds_lines
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(
      id: "p1", encounter_id: enc.fetch("id"), code: "90834",
      performers: [ Factory.untyped_identifier_performer(npi: Factory::RENDERING_NPI) ],
      reason_condition_ids: [ "c1" ]
    )
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])

    assert_equal 1, charge_set.lines.length
    assert_nil charge_set.rendering_provider_npi
    assert_includes problem_codes(charge_set), :rendering_provider_missing
  end

  def test_two_rendering_npis_yield_multiple_rendering_providers
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    p1 = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                           npi: "1999999992", reason_condition_ids: [ "c1" ])
    p2 = Factory.procedure(id: "p2", encounter_id: enc.fetch("id"), code: "90837",
                           npi: "1299999999", reason_condition_ids: [ "c1" ])
    charge_set = build(encounter: enc, procedures: [ p1, p2 ], conditions: [ cond ])

    assert_equal 2, charge_set.lines.length
    assert_nil charge_set.rendering_provider_npi
    assert_includes problem_codes(charge_set), :multiple_rendering_providers
  end

  # -- diagnoses --------------------------------------------------------------

  def test_diagnosis_fallback_by_encounter_rank_acceptance_scenario
    enc = Factory.encounter(
      diagnosis: [
        Factory.encounter_diagnosis_ref("c-secondary", rank: 2),
        Factory.encounter_diagnosis_ref("c-primary", rank: 1),
        Factory.encounter_diagnosis_ref("c-unranked")
      ]
    )
    c_primary = Factory.condition(id: "c-primary", icd10: "F41.1")
    c_secondary = Factory.condition(id: "c-secondary", icd10: "F32.9")
    c_unranked = Factory.condition(id: "c-unranked", icd10: "F33.0")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834")
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ c_secondary, c_primary, c_unranked ]
    )

    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ] ])
    assert_equal [ 1 ], charge_set.lines.first.diagnosis_sequences
  end

  def test_line_diagnosis_pointers_follow_procedure_reason_reference_order
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    c2 = Factory.condition(id: "c2", icd10: "F32.9")
    proc = Factory.procedure(
      id: "p1", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "c2", "c1" ]
    )
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ c1, c2 ])

    assert_equal [ "F32.9", "F41.1" ], charge_set.diagnoses.map(&:code)
    assert_equal [ 1, 2 ], charge_set.lines.first.diagnosis_sequences
  end

  def test_unresolved_condition_reference_yields_diagnosis_unresolved
    enc = Factory.encounter
    proc = Factory.procedure(
      id: "p1", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "missing" ]
    )
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )

    assert_includes problem_codes(charge_set), :diagnosis_unresolved
    problem = charge_set.problems.find { |p| p.code == :diagnosis_unresolved }
    assert_equal "Condition/missing", problem.reference
  end

  def test_line_with_no_resolvable_diagnosis_yields_no_diagnosis
    enc = Factory.encounter(diagnosis: [])
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834")
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [])

    assert_empty charge_set.lines
    assert_single_problem(charge_set, :no_diagnosis, reference: "Procedure/p1")
  end

  # -- coverage ---------------------------------------------------------------

  def test_coverage_is_built_from_fhir_without_subscriber_phi
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ cond ],
      coverage: Factory.coverage
    )

    cov = charge_set.coverage
    refute_nil cov
    assert_equal "PAYER-SYNTH-01", cov.payer_identifier
    assert_equal "active", cov.status
    assert_nil cov.subscriber_given_name
    assert_nil cov.subscriber_family_name
    assert_nil cov.subscriber_birth_date
    assert_nil cov.subscriber_gender
  end

  def test_nil_coverage_input_yields_nil_coverage_without_a_problem
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ], coverage: nil)

    assert_nil charge_set.coverage
    assert_empty charge_set.problems
  end

  # -- issue #748 rules D1–D11 (synthetic fixtures only) ----------------------

  def test_d1_every_diagnosis_reference_must_resolve_without_encounter_fallback_shortcuts
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    mixed_proc = Factory.procedure(
      id: "p-mixed", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "c1", "cX" ]
    )
    mixed = build(encounter: enc, procedures: [ mixed_proc ], conditions: [ c1 ])
    assert_empty mixed.lines
    assert_problems_include(mixed, :diagnosis_unresolved, reference: "Condition/cX")
    assert_problems_include(mixed, :no_diagnosis, reference: "Procedure/p-mixed")

    enc_fallback = Factory.encounter(
      diagnosis: [
        Factory.encounter_diagnosis_ref("c-missing", rank: 1),
        Factory.encounter_diagnosis_ref("c-secondary", rank: 2)
      ]
    )
    c_secondary = Factory.condition(id: "c-secondary", icd10: "F32.9")
    fallback_proc = Factory.procedure(id: "p-fallback", encounter_id: enc_fallback.fetch("id"), code: "90834")
    fallback = build(
      encounter: enc_fallback,
      procedures: [ fallback_proc ],
      conditions: [ c_secondary ]
    )
    assert_empty fallback.lines
    assert_problems_include(fallback, :diagnosis_unresolved, reference: "Condition/c-missing")
    assert_problems_include(fallback, :no_diagnosis, reference: "Procedure/p-fallback")
    refute_equal [ 1 ], fallback.lines.map(&:diagnosis_sequences).flatten

    enc_principal = Factory.encounter(
      diagnosis: [ Factory.encounter_diagnosis_ref("c1", rank: 1) ]
    )
    blocked_proc = Factory.procedure(
      id: "p-blocked", encounter_id: enc_principal.fetch("id"), code: "90834",
      reason_condition_ids: [ "c-missing" ]
    )
    blocked = build(
      encounter: enc_principal,
      procedures: [ blocked_proc ],
      conditions: [ c1 ]
    )
    assert_empty blocked.lines
    assert_problems_include(blocked, :diagnosis_unresolved, reference: "Condition/c-missing")
    assert_problems_include(blocked, :no_diagnosis, reference: "Procedure/p-blocked")
  end

  def test_d2_non_billable_condition_verification_status_blocks_lines
    enc = Factory.encounter
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c-refuted" ])

    %w[refuted entered-in-error unconfirmed].each do |status|
      cond = Factory.condition(id: "c-refuted", icd10: "F41.1", verification_status: status)
      charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])
      assert_empty charge_set.lines
      assert_problems_include(charge_set, :diagnosis_not_billable, reference: "Condition/c-refuted")
      assert_problems_include(charge_set, :no_diagnosis, reference: "Procedure/p1")
    end

    %w[confirmed provisional differential].each do |status|
      cond = Factory.condition(id: "c-ok", icd10: "F41.1", verification_status: status)
      charge_set = build(
        encounter: enc,
        procedures: [ Factory.procedure(id: "p-ok", encounter_id: enc.fetch("id"), code: "90834",
                                      reason_condition_ids: [ "c-ok" ]) ],
        conditions: [ cond ]
      )
      assert_equal 1, charge_set.lines.length
      refute_problems_include(charge_set, :diagnosis_not_billable)
    end

    cond_absent = Factory.condition(id: "c-absent", icd10: "F41.1")
    charge_set = build(
      encounter: enc,
      procedures: [ Factory.procedure(id: "p-absent", encounter_id: enc.fetch("id"), code: "90834",
                                    reason_condition_ids: [ "c-absent" ]) ],
      conditions: [ cond_absent ]
    )
    assert_equal 1, charge_set.lines.length
  end

  def test_d3_encounter_diagnosis_rank_must_be_positive_integer_when_present
    enc = Factory.encounter(
      diagnosis: [ Factory.encounter_diagnosis_ref("c1", rank: "1") ]
    )
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834")
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ c1 ])
    assert_empty charge_set.lines
    assert_problems_include(charge_set, :diagnosis_rank_invalid, reference: "Condition/c1")
    assert_problems_include(charge_set, :no_diagnosis, reference: "Procedure/p1")

    [ 0, -1 ].each do |bad_rank|
      enc_bad = Factory.encounter(
        diagnosis: [ Factory.encounter_diagnosis_ref("c-bad", rank: bad_rank) ]
      )
      cond = Factory.condition(id: "c-bad", icd10: "F32.9")
      bad_set = build(
        encounter: enc_bad,
        procedures: [ Factory.procedure(id: "p-bad", encounter_id: enc_bad.fetch("id"), code: "90834") ],
        conditions: [ cond ]
      )
      assert_empty bad_set.lines
      assert_problems_include(bad_set, :diagnosis_rank_invalid, reference: "Condition/c-bad")
    end

    enc_sort = Factory.encounter(
      diagnosis: [
        Factory.encounter_diagnosis_ref("c-unranked"),
        Factory.encounter_diagnosis_ref("c-ranked", rank: 1)
      ]
    )
    c_ranked = Factory.condition(id: "c-ranked", icd10: "F41.1")
    c_unranked = Factory.condition(id: "c-unranked", icd10: "F32.9")
    sorted = build(
      encounter: enc_sort,
      procedures: [ Factory.procedure(id: "p-sort", encounter_id: enc_sort.fetch("id"), code: "90834") ],
      conditions: [ c_unranked, c_ranked ]
    )
    assert_diagnoses_exact(sorted, [ [ 1, "F41.1" ] ])
    assert_equal 1, sorted.lines.length
  end

  def test_d4_diagnoses_deduplicate_by_icd10_and_cap_at_four_per_line
    enc = Factory.encounter
    c_a = Factory.condition(id: "c-a", icd10: "F41.1")
    c_b = Factory.condition(id: "c-b", icd10: "F41.1")
    dedupe_proc = Factory.procedure(
      id: "p-dedupe", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "c-a", "c-b" ]
    )
    deduped = build(encounter: enc, procedures: [ dedupe_proc ], conditions: [ c_a, c_b ])
    assert_equal 1, deduped.diagnoses.length
    assert_equal [ 1 ], deduped.lines.first.diagnosis_sequences

    codes = %w[F41.1 F32.9 F33.0 F34.1 F40.0]
    conditions = codes.each_with_index.map do |code, index|
      Factory.condition(id: "c#{index}", icd10: code)
    end
    too_many_proc = Factory.procedure(
      id: "p-many", encounter_id: enc.fetch("id"), code: "90837",
      reason_condition_ids: conditions.map { |c| c.fetch("id") }
    )
    too_many = build(encounter: enc, procedures: [ too_many_proc ], conditions: conditions)
    assert_empty too_many.lines
    assert_problems_include(too_many, :too_many_diagnoses, reference: "Procedure/p-many")
  end

  def test_d5_rendering_provider_counts_practitioner_performer_npi_only
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")

    org_only = Factory.procedure(
      id: "p-org", encounter_id: enc.fetch("id"), code: "90834",
      performers: [ Factory.organization_performer(npi: Factory::RENDERING_NPI) ],
      reason_condition_ids: [ "c1" ]
    )
    org_set = build(encounter: enc, procedures: [ org_only ], conditions: [ c1 ])
    assert_equal 1, org_set.lines.length
    assert_nil org_set.rendering_provider_npi
    assert_problems_include(org_set, :rendering_provider_missing, reference: "Procedure/p-org")

    ref_practitioner = Factory.procedure(
      id: "p-ref", encounter_id: enc.fetch("id"), code: "90834",
      performers: [ Factory.practitioner_reference_performer(npi: Factory::RENDERING_NPI) ],
      reason_condition_ids: [ "c1" ]
    )
    ref_set = build(encounter: enc, procedures: [ ref_practitioner ], conditions: [ c1 ])
    assert_equal Factory::RENDERING_NPI, ref_set.rendering_provider_npi

    dual = Factory.procedure(
      id: "p-dual", encounter_id: enc.fetch("id"), code: "90834",
      performers: [
        Factory.practitioner_performer(npi: Factory::RENDERING_NPI),
        Factory.practitioner_performer(npi: Factory::SECOND_RENDERING_NPI)
      ],
      reason_condition_ids: [ "c1" ]
    )
    dual_set = build(encounter: enc, procedures: [ dual ], conditions: [ c1 ])
    assert_equal 1, dual_set.lines.length
    assert_nil dual_set.rendering_provider_npi
    assert_problems_include(dual_set, :multiple_rendering_providers)

    non_npi = Factory.procedure(
      id: "p-non-npi", encounter_id: enc.fetch("id"), code: "90834", npi: nil,
      performers: [ {
        "actor" => {
          "identifier" => [ { "system" => "http://example.org/local-id", "value" => "LOCAL-1" } ]
        }
      } ],
      reason_condition_ids: [ "c1" ]
    )
    non_npi_set = build(encounter: enc, procedures: [ non_npi ], conditions: [ c1 ])
    assert_problems_include(non_npi_set, :rendering_provider_missing, reference: "Procedure/p-non-npi")
  end

  def test_d6_contradictory_or_unknown_encounter_modality_fails_closed
    enc = Factory.encounter(class_code: "AMB", audio_only_type: true)
    proc = Factory.procedure(
      id: "p-amb-phone", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "c1" ]
    )
    amb_phone = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )
    assert_empty amb_phone.lines
    assert_equal [ :encounter_modality_unknown ], problem_codes(amb_phone)

    enc_home = Factory.encounter(class_code: "AMB", at_home: true)
    amb_home = build(
      encounter: enc_home,
      procedures: [ Factory.procedure(id: "p-amb-home", encounter_id: enc_home.fetch("id"), code: "90834",
                                      reason_condition_ids: [ "c1" ]) ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )
    assert_empty amb_home.lines
    assert_equal [ :encounter_modality_unknown ], problem_codes(amb_home)

    enc_bad_system = Factory.encounter(class_code: "VR", class_system: "http://example.org/local-act")
    bad_system = build(
      encounter: enc_bad_system,
      procedures: [ Factory.procedure(id: "p-bad-class", encounter_id: enc_bad_system.fetch("id"),
                                    code: "90834", reason_condition_ids: [ "c1" ]) ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )
    assert_empty bad_system.lines
    assert_equal [ :encounter_modality_unknown ], problem_codes(bad_system)
  end

  def test_d7_audio_only_defaults_and_video_pos_by_location_physical_type
    c1 = Factory.condition(id: "c1", icd10: "F41.1")

    enc_home = Factory.encounter(class_code: "VR", at_home: true, audio_only_type: true)
    home_default = build(
      encounter: enc_home,
      procedures: [ Factory.procedure(id: "p-audio-home", encounter_id: enc_home.fetch("id"), code: "90837",
                                      reason_condition_ids: [ "c1" ]) ],
      conditions: [ c1 ]
    )
    home_line = home_default.lines.first
    assert_equal "10", home_line.place_of_service
    assert_equal [ "93" ], home_line.modifiers

    enc_away = Factory.encounter(class_code: "VR", location_physical_type: "ro", audio_only_type: true)
    away_default = build(
      encounter: enc_away,
      procedures: [ Factory.procedure(id: "p-audio-away", encounter_id: enc_away.fetch("id"), code: "90837",
                                      reason_condition_ids: [ "c1" ]) ],
      conditions: [ c1 ]
    )
    away_line = away_default.lines.first
    assert_equal "02", away_line.place_of_service
    assert_equal [ "93" ], away_line.modifiers

    blank_override = build(
      encounter: enc_home,
      procedures: [ Factory.procedure(id: "p-blank-mod", encounter_id: enc_home.fetch("id"), code: "90837",
                                      reason_condition_ids: [ "c1" ]) ],
      conditions: [ c1 ],
      coverage: Factory.coverage(audio_only_modifier: "   ")
    )
    assert_equal [ "93" ], blank_override.lines.first.modifiers

    enc_room = Factory.encounter(class_code: "VR", video_type: true, location_physical_type: "ro")
    video_room = build(
      encounter: enc_room,
      procedures: [ Factory.procedure(id: "p-video-room", encounter_id: enc_room.fetch("id"), code: "90837",
                                      reason_condition_ids: [ "c1" ]) ],
      conditions: [ c1 ]
    )
    room_line = video_room.lines.first
    assert_equal "02", room_line.place_of_service
    assert_equal [ "95" ], room_line.modifiers
  end

  def test_d8_charge_set_enforces_icd10_cm_and_cpt_hcpcs_procedure_systems
    enc = Factory.encounter
    snomed_only = Factory.condition(id: "c-snomed", snomed_code: "48694002")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c-snomed" ])
    unresolved = build(encounter: enc, procedures: [ proc ], conditions: [ snomed_only ])
    assert_empty unresolved.lines
    assert_problems_include(unresolved, :diagnosis_unresolved, reference: "Condition/c-snomed")

    local_proc = Factory.procedure(
      id: "p-local", encounter_id: enc.fetch("id"), code: "90834",
      code_system: "http://example.org/local-codes",
      reason_condition_ids: [ "c1" ]
    )
    local = build(
      encounter: enc,
      procedures: [ local_proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ]
    )
    assert_empty local.lines
    assert_problems_include(local, :procedure_code_missing, reference: "Procedure/p-local")
    refute_problems_include(local, :code_not_in_charge_set)
  end

  def test_d9_serviced_date_uses_period_start_and_rejects_malformed_datetimes
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    period_proc = Factory.procedure(
      id: "p-period", encounter_id: enc.fetch("id"), code: "90837",
      performed_at: "2026-08-15T23:30:00-07:00",
      performed_end: "2026-08-16T00:20:00-07:00",
      reason_condition_ids: [ "c1" ]
    )
    period_set = build(encounter: enc, procedures: [ period_proc ], conditions: [ c1 ])
    line = period_set.lines.first
    assert_equal Date.new(2026, 8, 15), line.serviced_date
    assert_equal 50, line.documented_minutes

    %w[2026-08-15Tnonsense 2026-13-01].each do |bad_instant|
      bad_proc = Factory.procedure(
        id: "p-bad-date", encounter_id: enc.fetch("id"), code: "90834",
        performed_at: bad_instant, reason_condition_ids: [ "c1" ]
      )
      bad_set = build(encounter: enc, procedures: [ bad_proc ], conditions: [ c1 ])
      assert_empty bad_set.lines
      assert_problems_include(bad_set, :serviced_date_missing, reference: "Procedure/p-bad-date")
    end
  end

  def test_d10_duplicate_procedure_id_emits_one_line_and_duplicate_procedure_problem
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p-dup", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(encounter: enc, procedures: [ proc, proc.dup ], conditions: [ c1 ])

    assert_equal 1, charge_set.lines.length
    assert_problems_include(charge_set, :duplicate_procedure, reference: "Procedure/p-dup")
  end

  # Amended in round 8 (continue): only active coverage is used. This carried
  # "cancelled", which test_r8_c_coverage_that_is_not_active_is_not_used now covers.
  def test_d11_coverage_status_and_reference_without_member_identifier_in_inspect
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c1" ])
    member_id = "MEMBER-SYNTH-999"
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ c1 ],
      coverage: Factory.coverage(id: "cov-synth-1", status: "active", member_id: member_id)
    )

    cov = charge_set.coverage
    refute_nil cov
    assert_equal "active", cov.status
    assert_equal "Coverage/cov-synth-1", cov.identifier
    refute_includes charge_set.inspect, member_id
  end

  # -- issue #748 rules E1–E7 (review round 2; synthetic fixtures only) ------

  def test_e1_claim_diagnoses_come_only_from_billed_lines
    enc = Factory.encounter(diagnosis: [])
    c_a = Factory.condition(id: "cA", icd10: "F43.10")
    c_b = Factory.condition(id: "cB", icd10: "F41.1")
    p_a = Factory.procedure(
      id: "pA", encounter_id: enc.fetch("id"), code: "90791",
      reason_condition_ids: [ "cA" ]
    )
    p_b = Factory.procedure(
      id: "pB", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "cB" ]
    )
    case_a = build(
      encounter: enc,
      procedures: [ p_a, p_b ],
      conditions: [ c_a, c_b ],
      price_list: Factory.price_map(
        "90791" => nil,
        "90834" => BigDecimal("120.00")
      )
    )
    assert_equal 1, case_a.lines.length
    assert_equal "90834", case_a.lines.first.procedure_code
    assert_equal [ 1 ], case_a.lines.first.diagnosis_sequences
    assert_diagnoses_exact(case_a, [ [ 1, "F41.1" ] ])
    assert_problems_exact(case_a, [ [ :no_price, "Procedure/pA" ] ])

    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    c2 = Factory.condition(id: "c2", icd10: "F32.9")
    p_a_mixed = Factory.procedure(
      id: "pA-mixed", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "c1", "cX" ]
    )
    p_b_ok = Factory.procedure(
      id: "pB-ok", encounter_id: enc.fetch("id"), code: "90837",
      reason_condition_ids: [ "c2" ]
    )
    case_b = build(
      encounter: enc,
      procedures: [ p_a_mixed, p_b_ok ],
      conditions: [ c1, c2 ]
    )
    assert_equal 1, case_b.lines.length
    assert_equal "90837", case_b.lines.first.procedure_code
    assert_equal [ 1 ], case_b.lines.first.diagnosis_sequences
    assert_diagnoses_exact(case_b, [ [ 1, "F32.9" ] ])
    assert_problems_exact(case_b, [
      [ :diagnosis_unresolved, "Condition/cX" ],
      [ :no_diagnosis, "Procedure/pA-mixed" ]
    ])

    codes = %w[F41.1 F32.9 F33.0 F34.1 F40.0]
    five_conds = codes.each_with_index.map { |code, i| Factory.condition(id: "c#{i + 1}", icd10: code) }
    c6 = Factory.condition(id: "c6", icd10: "F42.0")
    p_a_many = Factory.procedure(
      id: "pA-many", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: five_conds.map { |c| c.fetch("id") }
    )
    p_b_six = Factory.procedure(
      id: "pB-six", encounter_id: enc.fetch("id"), code: "90837",
      reason_condition_ids: [ "c6" ]
    )
    case_c = build(
      encounter: enc,
      procedures: [ p_a_many, p_b_six ],
      conditions: five_conds + [ c6 ]
    )
    assert_equal 1, case_c.lines.length
    assert_equal "90837", case_c.lines.first.procedure_code
    assert_equal [ 1 ], case_c.lines.first.diagnosis_sequences
    assert_diagnoses_exact(case_c, [ [ 1, "F42.0" ] ])
    assert_problems_exact(case_c, [ [ :too_many_diagnoses, "Procedure/pA-many" ] ])
  end

  def test_e2_rendering_provider_actor_reference_or_practitioner_type_only
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")

    untyped = Factory.procedure(
      id: "p-untyped", encounter_id: enc.fetch("id"), code: "90834",
      performers: [ Factory.untyped_identifier_performer ],
      reason_condition_ids: [ "c1" ]
    )
    untyped_set = build(encounter: enc, procedures: [ untyped ], conditions: [ c1 ])
    assert_equal 1, untyped_set.lines.length
    assert_nil untyped_set.rendering_provider_npi
    assert_problems_exact(untyped_set, [ [ :rendering_provider_missing, "Procedure/p-untyped" ] ])

    org_ref = Factory.procedure(
      id: "p-org-ref", encounter_id: enc.fetch("id"), code: "90834",
      performers: [ {
        "actor" => {
          "type" => "Practitioner",
          "reference" => "Organization/o1",
          "identifier" => [ { "system" => Factory::NPI, "value" => Factory::RENDERING_NPI } ]
        }
      } ],
      reason_condition_ids: [ "c1" ]
    )
    org_ref_set = build(encounter: enc, procedures: [ org_ref ], conditions: [ c1 ])
    assert_equal 1, org_ref_set.lines.length
    assert_nil org_ref_set.rendering_provider_npi
    assert_problems_exact(org_ref_set, [ [ :rendering_provider_missing, "Procedure/p-org-ref" ] ])

    typed = Factory.procedure(
      id: "p-typed", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "c1" ]
    )
    typed_set = build(encounter: enc, procedures: [ typed ], conditions: [ c1 ])
    assert_equal Factory::RENDERING_NPI, typed_set.rendering_provider_npi
    assert_empty typed_set.problems
  end

  def test_e3_condition_verification_status_gates_billable_diagnoses
    enc = Factory.encounter
    base_proc = lambda do |cond_id|
      Factory.procedure(
        id: "p-#{cond_id}", encounter_id: enc.fetch("id"), code: "90834",
        reason_condition_ids: [ cond_id ]
      )
    end

    cond_absent = Factory.condition(id: "c-absent", icd10: "F41.1")
    absent_set = build(
      encounter: enc,
      procedures: [ base_proc.call("c-absent") ],
      conditions: [ cond_absent ]
    )
    assert_equal 1, absent_set.lines.length
    assert_diagnoses_exact(absent_set, [ [ 1, "F41.1" ] ])
    assert_empty absent_set.problems

    %w[confirmed provisional differential].each do |status|
      cid = "c-#{status}"
      cond = Factory.condition(id: cid, icd10: "F41.1", verification_status: status)
      charge_set = build(
        encounter: enc,
        procedures: [ base_proc.call(cid) ],
        conditions: [ cond ]
      )
      assert_equal 1, charge_set.lines.length, status
      assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ] ])
      assert_empty charge_set.problems
    end

    %w[refuted entered-in-error unconfirmed bogus-status].each do |status|
      cid = "c-bad-#{status}"
      cond = Factory.condition(id: cid, icd10: "F41.1", verification_status: status)
      charge_set = build(
        encounter: enc,
        procedures: [ base_proc.call(cid) ],
        conditions: [ cond ]
      )
      assert_empty charge_set.lines
      assert_empty charge_set.diagnoses
      assert_problems_exact(charge_set, [
        [ :diagnosis_not_billable, "Condition/#{cid}" ],
        [ :no_diagnosis, "Procedure/p-#{cid}" ]
      ])
    end

    cond_wrong_system = Factory.condition(
      id: "c-wrong-sys", icd10: "F41.1",
      verification_status: "confirmed", verification_system: "http://example.org/local-ver"
    )
    wrong_system = build(
      encounter: enc,
      procedures: [ base_proc.call("c-wrong-sys") ],
      conditions: [ cond_wrong_system ]
    )
    assert_empty wrong_system.lines
    assert_empty wrong_system.diagnoses
    assert_problems_exact(wrong_system, [
      [ :diagnosis_not_billable, "Condition/c-wrong-sys" ],
      [ :no_diagnosis, "Procedure/p-c-wrong-sys" ]
    ])
  end

  def test_e4_fallback_pins_encounter_diagnosis_rules
    enc_unresolved = Factory.encounter(
      diagnosis: [
        Factory.encounter_diagnosis_ref("c1", rank: 1),
        Factory.encounter_diagnosis_ref("cX", rank: 2)
      ]
    )
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    fallback_proc = Factory.procedure(id: "p-fallback", encounter_id: enc_unresolved.fetch("id"), code: "90834")
    unresolved_set = build(
      encounter: enc_unresolved,
      procedures: [ fallback_proc ],
      conditions: [ c1 ]
    )
    assert_empty unresolved_set.lines
    assert_empty unresolved_set.diagnoses
    assert_problems_exact(unresolved_set, [
      [ :diagnosis_unresolved, "Condition/cX" ],
      [ :no_diagnosis, "Procedure/p-fallback" ]
    ])

    enc_bad_rank = Factory.encounter(
      diagnosis: [
        Factory.encounter_diagnosis_ref("c1", rank: "1"),
        Factory.encounter_diagnosis_ref("c2", rank: 2)
      ]
    )
    c2 = Factory.condition(id: "c2", icd10: "F32.9")
    rank_proc = Factory.procedure(id: "p-rank", encounter_id: enc_bad_rank.fetch("id"), code: "90834")
    bad_rank_set = build(
      encounter: enc_bad_rank,
      procedures: [ rank_proc ],
      conditions: [ c1, c2 ]
    )
    assert_empty bad_rank_set.lines
    assert_empty bad_rank_set.diagnoses
    assert_problems_exact(bad_rank_set, [
      [ :diagnosis_rank_invalid, "Condition/c1" ],
      [ :no_diagnosis, "Procedure/p-rank" ]
    ])
  end

  def test_e5_units_stay_one_for_long_90837_session
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(
      id: "p1", encounter_id: enc.fetch("id"), code: "90837",
      performed_at: "2026-08-15T14:00:00-07:00",
      performed_end: "2026-08-15T15:40:00-07:00",
      reason_condition_ids: [ "c1" ]
    )
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ c1 ])

    assert_equal 1, charge_set.lines.length
    line = charge_set.lines.first
    assert_equal 1, line.units
    assert_equal 100, line.documented_minutes
    assert_empty charge_set.problems
  end

  def test_e6_encounter_modality_terminology_systems_are_strict
    c1 = Factory.condition(id: "c1", icd10: "F41.1")

    other_physical_system = "http://example.org/not-location-physical-type"

    # "ho" in another system says nothing about the place, so a video visit
    # whose only location carries it has no known place of service.
    enc_only_wrong_home = Factory.encounter(
      class_code: "VR",
      video_type: true,
      location_physical_type: "ho",
      location_physical_system: other_physical_system
    )
    only_wrong_home = build(
      encounter: enc_only_wrong_home,
      procedures: [ Factory.procedure(id: "p-vr-only-ho", encounter_id: enc_only_wrong_home.fetch("id"),
                                      code: "90837", reason_condition_ids: [ "c1" ]) ],
      conditions: [ c1 ]
    )
    assert_modality_unknown(only_wrong_home, "ho only in another system")

    # Beside a location the HL7 system places in a room, it still is not home.
    enc_wrong_home = Factory.encounter(
      class_code: "VR",
      video_type: true,
      locations: [
        Factory.location_entry(Factory.coding(other_physical_system, "ho"), id: "loc-synth-other"),
        Factory.location_entry(Factory.coding(Factory::LOCATION_PHYSICAL, "ro"))
      ]
    )
    wrong_home = build(
      encounter: enc_wrong_home,
      procedures: [ Factory.procedure(id: "p-vr-ho", encounter_id: enc_wrong_home.fetch("id"), code: "90837",
                                        reason_condition_ids: [ "c1" ]) ],
      conditions: [ c1 ]
    )
    assert_equal 1, wrong_home.lines.length
    home_line = wrong_home.lines.first
    assert_equal "02", home_line.place_of_service
    assert_equal [ "95" ], home_line.modifiers
    assert_equal :telehealth_other, home_line.encounter_modality
    assert_empty wrong_home.problems

    enc_wrong_phone = Factory.encounter(
      class_code: "VR",
      at_home: true,
      audio_only_type: true,
      telephone_type_system: "http://example.org/not-snomed"
    )
    # The telephone code in another system says neither audio-only nor video.
    only_wrong_phone = build(
      encounter: enc_wrong_phone,
      procedures: [ Factory.procedure(id: "p-vr-only-type", encounter_id: enc_wrong_phone.fetch("id"),
                                      code: "90837", reason_condition_ids: [ "c1" ]) ],
      conditions: [ c1 ]
    )
    assert_modality_unknown(only_wrong_phone, "telephone code only in another system")

    # Beside a VIDEOCONF type it does not turn the visit into audio-only.
    enc_wrong_phone = Factory.encounter(
      class_code: "VR",
      at_home: true,
      audio_only_type: true,
      video_type: true,
      telephone_type_system: "http://example.org/not-snomed"
    )
    wrong_phone = build(
      encounter: enc_wrong_phone,
      procedures: [ Factory.procedure(id: "p-vr-type", encounter_id: enc_wrong_phone.fetch("id"), code: "90837",
                                        reason_condition_ids: [ "c1" ]) ],
      conditions: [ c1 ]
    )
    assert_equal 1, wrong_phone.lines.length
    phone_line = wrong_phone.lines.first
    assert_equal "10", phone_line.place_of_service
    assert_equal [ "95" ], phone_line.modifiers
    assert_equal :telehealth_patient_home, phone_line.encounter_modality
    refute_includes phone_line.modifiers, "93"
    assert_empty wrong_phone.problems
  end

  def test_e7_procedure_without_id_is_procedure_missing_id
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(
      id: nil, encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "c1" ]
    )
    charge_set = build(encounter: enc, procedures: [ proc, proc.dup ], conditions: [ c1 ])

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [ [ :procedure_missing_id, nil ] ])
  end

  # -- issue #748 rules G1–G10 (review round 3; synthetic fixtures only) ------

  def test_g1_coverage_payer_must_be_organization
    trap_id = "MRN-SYNTH-12345"
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c1" ])
    patient_payor = [ {
      "reference" => "Patient/pat-synth-selfpay",
      "identifier" => { "value" => trap_id }
    } ]
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ c1 ],
      coverage: Factory.coverage(id: "cov-g1", payor: patient_payor)
    )

    assert_equal 1, charge_set.lines.length
    assert_nil charge_set.coverage.payer_identifier
    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ] ])
    assert_problems_exact(charge_set, [ [ :coverage_payer_not_organization, "Coverage/cov-g1" ] ])
    refute_includes charge_set.inspect, trap_id
  end

  def test_g2_rendering_npi_system_on_practitioner_performer
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    dual_ids = [
      { "system" => Factory::STAFF_ID_SYSTEM, "value" => "STAFF-42" },
      { "system" => Factory::NPI, "value" => Factory::RENDERING_NPI }
    ]
    with_npi = Factory.procedure(
      id: "p-npi", encounter_id: enc.fetch("id"), code: "90834",
      performers: [ Factory.practitioner_performer_with_identifiers(identifiers: dual_ids) ],
      reason_condition_ids: [ "c1" ]
    )
    npi_set = build(encounter: enc, procedures: [ with_npi ], conditions: [ c1 ])
    assert_equal Factory::RENDERING_NPI, npi_set.rendering_provider_npi
    assert_empty npi_set.problems

    staff_only = Factory.procedure(
      id: "p-staff", encounter_id: enc.fetch("id"), code: "90834",
      performers: [
        Factory.practitioner_performer_with_identifiers(
          identifiers: [ { "system" => Factory::STAFF_ID_SYSTEM, "value" => "STAFF-42" } ]
        )
      ],
      reason_condition_ids: [ "c1" ]
    )
    staff_set = build(encounter: enc, procedures: [ staff_only ], conditions: [ c1 ])
    assert_equal 1, staff_set.lines.length
    assert_nil staff_set.rendering_provider_npi
    assert_problems_exact(staff_set, [ [ :rendering_provider_missing, "Procedure/p-staff" ] ])
  end

  def test_g3_duplicate_encounter_diagnosis_rank_is_ambiguous
    enc = Factory.encounter(
      id: "enc-g3",
      diagnosis: [
        Factory.encounter_diagnosis_ref("c-a", rank: 1),
        Factory.encounter_diagnosis_ref("c-b", rank: 1)
      ]
    )
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834")
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [
        Factory.condition(id: "c-a", icd10: "F41.1"),
        Factory.condition(id: "c-b", icd10: "F32.9")
      ]
    )

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [
      [ :diagnosis_rank_ambiguous, "Encounter/enc-g3" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])
  end

  def test_g4_procedure_with_conflicting_cpt_codes_is_ambiguous
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    ambiguous = Factory.procedure(
      id: "p-ambig", encounter_id: enc.fetch("id"), code: "90834",
      code_codings: [
        { "system" => Factory::CPT, "code" => "90834" },
        { "system" => Factory::CPT, "code" => "90837" }
      ],
      reason_condition_ids: [ "c1" ]
    )
    ambiguous_set = build(encounter: enc, procedures: [ ambiguous ], conditions: [ c1 ])
    assert_empty ambiguous_set.lines
    assert_empty ambiguous_set.diagnoses
    assert_problems_exact(ambiguous_set, [ [ :procedure_code_ambiguous, "Procedure/p-ambig" ] ])

    repeated = Factory.procedure(
      id: "p-dup-code", encounter_id: enc.fetch("id"), code: "90834",
      code_codings: [
        { "system" => Factory::CPT, "code" => "90834" },
        { "system" => Factory::CPT, "code" => "90834" }
      ],
      reason_condition_ids: [ "c1" ]
    )
    repeated_set = build(encounter: enc, procedures: [ repeated ], conditions: [ c1 ])
    assert_equal 1, repeated_set.lines.length
    assert_empty repeated_set.problems
  end

  def test_g5_audio_only_modifier_must_be_two_uppercase_alphanumeric_chars
    enc = Factory.encounter(class_code: "VR", at_home: true, audio_only_type: true)
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90837",
                             reason_condition_ids: [ "c1" ])

    valid = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ c1 ],
      coverage: Factory.coverage(id: "cov-valid", audio_only_modifier: "FQ")
    )
    assert_equal 1, valid.lines.length
    assert_equal [ "FQ" ], valid.lines.first.modifiers
    assert_empty valid.problems

    [ "fq", "Jane prefers phone", "F" ].each do |bad_modifier|
      bad = build(
        encounter: enc,
        procedures: [ Factory.procedure(id: "p-bad-#{bad_modifier.hash.abs}", encounter_id: enc.fetch("id"),
                                        code: "90837", reason_condition_ids: [ "c1" ]) ],
        conditions: [ c1 ],
        coverage: Factory.coverage(id: "cov-bad", audio_only_modifier: bad_modifier)
      )
      assert_empty bad.lines, bad_modifier
      assert_problems_exact(bad, [ [ :audio_only_modifier_invalid, "Coverage/cov-bad" ] ])
    end
  end

  def test_g6_serviced_date_rejects_hour_24_and_malformed_datetime_without_period_fallback
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")

    hour24 = Factory.procedure(
      id: "p-hour24", encounter_id: enc.fetch("id"), code: "90834",
      performed_at: nil, performed_date_time: "2026-08-15T24:00:00Z",
      reason_condition_ids: [ "c1" ]
    )
    hour24_set = build(encounter: enc, procedures: [ hour24 ], conditions: [ c1 ])
    assert_empty hour24_set.lines
    assert_problems_exact(hour24_set, [ [ :serviced_date_missing, "Procedure/p-hour24" ] ])

    no_fallback = Factory.procedure(
      id: "p-no-fallback", encounter_id: enc.fetch("id"), code: "90834",
      performed_at: "2026-08-15T14:00:00-07:00",
      performed_end: "2026-08-15T15:00:00-07:00",
      performed_date_time: "2026-08-15Tnonsense",
      reason_condition_ids: [ "c1" ]
    )
    no_fallback_set = build(encounter: enc, procedures: [ no_fallback ], conditions: [ c1 ])
    assert_empty no_fallback_set.lines
    assert_problems_exact(no_fallback_set, [ [ :serviced_date_missing, "Procedure/p-no-fallback" ] ])
  end

  def test_g7_home_location_requires_absent_active_or_completed_status
    enc = Factory.encounter(
      class_code: "VR",
      video_type: true,
      locations: [
        {
          "status" => "planned",
          "location" => { "reference" => "Location/loc-planned-home" },
          "physicalType" => {
            "coding" => [ { "system" => Factory::LOCATION_PHYSICAL, "code" => "ho" } ]
          }
        },
        {
          "status" => "completed",
          "location" => { "reference" => "Location/loc-room" },
          "physicalType" => {
            "coding" => [ { "system" => Factory::LOCATION_PHYSICAL, "code" => "ro" } ]
          }
        }
      ]
    )
    c1 = Factory.condition(id: "c1", icd10: "F41.1")
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90837",
                             reason_condition_ids: [ "c1" ])
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ c1 ])

    assert_equal 1, charge_set.lines.length
    line = charge_set.lines.first
    assert_equal "02", line.place_of_service
    assert_equal [ "95" ], line.modifiers
    assert_empty charge_set.problems
  end

  def test_g8_claim_diagnoses_only_include_fallback_principal_not_all_encounter_dx
    icd_codes = %w[F41.1 F32.9 F33.0 F34.1 F40.0 F41.0 F42.0 F43.10 F43.20 F44.0 F45.0 F48.1 F50.0]
    diagnosis_refs = icd_codes.each_with_index.map do |_code, index|
      Factory.encounter_diagnosis_ref("c-rank-#{index + 1}", rank: index + 1)
    end
    enc = Factory.encounter(id: "enc-g8", diagnosis: diagnosis_refs)
    conditions = icd_codes.each_with_index.map do |code, index|
      Factory.condition(id: "c-rank-#{index + 1}", icd10: code)
    end
    proc = Factory.procedure(id: "p-fallback", encounter_id: enc.fetch("id"), code: "90834")
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: conditions)

    assert_equal 1, charge_set.lines.length
    assert_equal 1, charge_set.diagnoses.length
    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ] ])
    assert_equal [ 1 ], charge_set.lines.first.diagnosis_sequences
    assert_empty charge_set.problems
  end

  def test_g9_encounter_class_with_multiple_act_code_codings_is_unknown_modality
    enc = Factory.encounter(
      class_codings: [
        { "system" => Factory::ACT_CODE, "code" => "AMB" },
        { "system" => Factory::ACT_CODE, "code" => "VR" }
      ]
    )
    proc = Factory.procedure(
      id: "p1", encounter_id: enc.fetch("id"), code: "90834",
      reason_condition_ids: [ "c1" ]
    )
    charge_set = build(
      encounter: enc,
      procedures: [ proc ],
      conditions: [ Factory.condition(id: "c1", icd10: "F41.1") ],
      price_list: refute_price_list_called
    )

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [ [ :encounter_modality_unknown, nil ] ])
  end

  def test_g10_every_verification_status_coding_must_be_billable_in_cvs
    enc = Factory.encounter
    base_proc = lambda do |cond_id|
      Factory.procedure(
        id: "p-#{cond_id}", encounter_id: enc.fetch("id"), code: "90834",
        reason_condition_ids: [ cond_id ]
      )
    end
    cvs = Factory::CONDITION_VERIFICATION

    mixed_local = Factory.condition(
      id: "c-mixed-local",
      icd10: "F41.1",
      verification_codings: [
        { "system" => "http://example.org/local-ver", "code" => "refuted" },
        { "system" => cvs, "code" => "confirmed" }
      ]
    )
    mixed_set = build(
      encounter: enc,
      procedures: [ base_proc.call("c-mixed-local") ],
      conditions: [ mixed_local ]
    )
    assert_empty mixed_set.lines
    assert_empty mixed_set.diagnoses
    assert_problems_exact(mixed_set, [
      [ :diagnosis_not_billable, "Condition/c-mixed-local" ],
      [ :no_diagnosis, "Procedure/p-c-mixed-local" ]
    ])

    confirmed_then_refuted = Factory.condition(
      id: "c-c-then-r",
      icd10: "F41.1",
      verification_codings: [
        { "system" => cvs, "code" => "confirmed" },
        { "system" => cvs, "code" => "refuted" }
      ]
    )
    ctr_set = build(
      encounter: enc,
      procedures: [ base_proc.call("c-c-then-r") ],
      conditions: [ confirmed_then_refuted ]
    )
    assert_empty ctr_set.lines
    assert_problems_exact(ctr_set, [
      [ :diagnosis_not_billable, "Condition/c-c-then-r" ],
      [ :no_diagnosis, "Procedure/p-c-c-then-r" ]
    ])

    refuted_then_confirmed = Factory.condition(
      id: "c-r-then-c",
      icd10: "F41.1",
      verification_codings: [
        { "system" => cvs, "code" => "refuted" },
        { "system" => cvs, "code" => "confirmed" }
      ]
    )
    rtc_set = build(
      encounter: enc,
      procedures: [ base_proc.call("c-r-then-c") ],
      conditions: [ refuted_then_confirmed ]
    )
    assert_empty rtc_set.lines
    assert_problems_exact(rtc_set, [
      [ :diagnosis_not_billable, "Condition/c-r-then-c" ],
      [ :no_diagnosis, "Procedure/p-c-r-then-c" ]
    ])
  end

  # -- issue #748 rules H1–H4 (round 4 findings and chair decisions; synthetic fixtures only) --

  # H1: every coding in the required system counts. Two distinct codes in one
  # CodeableConcept are ambiguous and fail closed; the first one never wins.

  def test_h1_two_distinct_snomed_codes_in_one_type_concept_with_amb_is_unknown
    [
      [ Factory::CONSULTATION_ENCOUNTER, Factory::TELEPHONE_ENCOUNTER ],
      [ Factory::TELEPHONE_ENCOUNTER, Factory::CONSULTATION_ENCOUNTER ]
    ].each do |codes|
      concept = Factory.type_concept(*codes.map { |code| Factory.coding(Factory::SNOMED, code) })
      enc = Factory.encounter(class_code: "AMB", type_concepts: [ concept ])

      assert_modality_unknown(build_visit(enc), "AMB with SNOMED #{codes.inspect} in one type concept")
    end
  end

  def test_h1_two_distinct_snomed_codes_in_one_type_concept_with_vr_at_home_is_unknown
    [
      [ Factory::CONSULTATION_ENCOUNTER, Factory::TELEPHONE_ENCOUNTER ],
      [ Factory::TELEPHONE_ENCOUNTER, Factory::CONSULTATION_ENCOUNTER ]
    ].each do |codes|
      concept = Factory.type_concept(*codes.map { |code| Factory.coding(Factory::SNOMED, code) })
      enc = Factory.encounter(class_code: "VR", at_home: true, type_concepts: [ concept ])

      assert_modality_unknown(build_visit(enc), "VR at home with SNOMED #{codes.inspect} in one type concept")
    end
  end

  # The ambiguous concept is not read as absent: a VIDEOCONF type beside it
  # does not make the visit a clean video visit.
  def test_h1_ambiguous_type_concept_beside_a_videoconf_type_is_still_unknown
    concept = Factory.type_concept(
      Factory.coding(Factory::SNOMED, Factory::CONSULTATION_ENCOUNTER),
      Factory.coding(Factory::SNOMED, Factory::TELEPHONE_ENCOUNTER)
    )
    enc = Factory.encounter(class_code: "VR", at_home: true, video_type: true, type_concepts: [ concept ])

    assert_modality_unknown(build_visit(enc), "VIDEOCONF beside an ambiguous SNOMED type concept")
  end

  def test_h1_separate_unambiguous_type_concepts_with_a_telephone_concept_bill_audio_only
    enc = Factory.encounter(
      class_code: "VR",
      at_home: true,
      type_concepts: [
        Factory.type_concept(Factory.coding(Factory::SNOMED, Factory::TELEPHONE_ENCOUNTER)),
        Factory.type_concept(Factory.coding(Factory::SNOMED, Factory::CONSULTATION_ENCOUNTER))
      ]
    )

    assert_single_line(build_visit(enc), modality: :audio_only, place_of_service: "10", modifiers: [ "93" ])
  end

  def test_h1_ambiguous_location_physical_type_with_vr_is_unknown
    [ %w[ro ho], %w[ho ro] ].each do |codes|
      enc = Factory.encounter(
        class_code: "VR",
        video_type: true,
        location_physical_codings: codes.map { |code| Factory.coding(Factory::LOCATION_PHYSICAL, code) }
      )

      assert_modality_unknown(build_visit(enc), "VR video with physical type #{codes.inspect}")
    end
  end

  def test_h1_ambiguous_location_physical_type_with_amb_is_unknown
    [ %w[ro ho], %w[ho ro] ].each do |codes|
      enc = Factory.encounter(
        class_code: "AMB",
        location_physical_codings: codes.map { |code| Factory.coding(Factory::LOCATION_PHYSICAL, code) }
      )

      assert_modality_unknown(build_visit(enc), "AMB with physical type #{codes.inspect}")
    end
  end

  def test_h1_other_system_physical_type_coding_is_ignored_and_ho_counts_as_home
    codings = [
      Factory.coding("http://example.org/not-location-physical-type", "x"),
      Factory.coding(Factory::LOCATION_PHYSICAL, "ho")
    ]

    video = Factory.encounter(class_code: "VR", video_type: true, location_physical_codings: codings)
    assert_single_line(build_visit(video), modality: :telehealth_patient_home, place_of_service: "10",
                                           modifiers: [ "95" ])

    ambulatory = Factory.encounter(class_code: "AMB", location_physical_codings: codings)
    assert_modality_unknown(build_visit(ambulatory), "AMB at a home location")
  end

  def test_h1_condition_with_two_distinct_icd10_codes_is_not_billable
    enc = Factory.encounter
    [ %w[F41.1 F32.9], %w[F32.9 F41.1] ].each do |codes|
      cond = Factory.condition(
        id: "c-two-codes",
        code_codings: codes.map { |code| Factory.coding(Factory::ICD10, code) }
      )
      proc = Factory.procedure(id: "p-two-codes", encounter_id: enc.fetch("id"), code: "90834",
                               reason_condition_ids: [ "c-two-codes" ])
      charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])

      assert_empty charge_set.lines, "expected no line for ICD-10-CM #{codes.inspect}"
      assert_empty charge_set.diagnoses, "expected no diagnosis for ICD-10-CM #{codes.inspect}"
      assert_problems_include(charge_set, :no_diagnosis, reference: "Procedure/p-two-codes")
    end
  end

  def test_h1_condition_with_the_same_icd10_code_twice_bills
    enc = Factory.encounter
    cond = Factory.condition(
      id: "c-same-code",
      code_codings: [ Factory.coding(Factory::ICD10, "F41.1"), Factory.coding(Factory::ICD10, "F41.1") ]
    )
    proc = Factory.procedure(id: "p-same-code", encounter_id: enc.fetch("id"), code: "90834",
                             reason_condition_ids: [ "c-same-code" ])
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])

    assert_equal 1, charge_set.lines.length
    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ] ])
    assert_empty charge_set.problems
  end

  # H2: a virtual visit must say video or audio-only, and home or not. Nothing
  # is guessed from what the encounter leaves out.

  def test_h2_vr_without_a_video_or_audio_type_is_unknown
    at_home = Factory.encounter(class_code: "VR", at_home: true)
    assert_modality_unknown(build_visit(at_home), "VR at home with no type")

    in_room = Factory.encounter(class_code: "VR", location_physical_type: "ro")
    assert_modality_unknown(build_visit(in_room), "VR in a room with no type")
  end

  def test_h2_vr_video_without_a_location_is_unknown
    enc = Factory.encounter(class_code: "VR", video_type: true)

    assert_modality_unknown(build_visit(enc), "VR video with no location")
  end

  def test_h2_vr_video_without_a_usable_location_physical_type_is_unknown
    hl7 = Factory::LOCATION_PHYSICAL
    {
      "a location with no physical type" => [ Factory.location_entry ],
      "only a planned room" => [ Factory.location_entry(Factory.coding(hl7, "ro"), status: "planned") ],
      "only a planned home" => [ Factory.location_entry(Factory.coding(hl7, "ho"), status: "planned") ]
    }.each do |label, locations|
      enc = Factory.encounter(class_code: "VR", video_type: true, locations: locations)

      assert_modality_unknown(build_visit(enc), "VR video with #{label}")
    end
  end

  def test_h2_vr_audio_only_without_a_location_is_unknown
    snomed = Factory.encounter(class_code: "VR", audio_only_type: true)
    assert_modality_unknown(build_visit(snomed), "VR SNOMED telephone with no location")

    phone = Factory.encounter(class_code: "VR", phone_mode_type: true)
    assert_modality_unknown(build_visit(phone), "VR PHONE with no location")
  end

  def test_h2_vr_saying_both_video_and_audio_only_is_unknown
    video_and_phone = Factory.encounter(class_code: "VR", at_home: true, video_type: true, phone_mode_type: true)
    assert_modality_unknown(build_visit(video_and_phone), "VIDEOCONF and PHONE type concepts")

    video_and_telephone = Factory.encounter(class_code: "VR", at_home: true, video_type: true,
                                            audio_only_type: true)
    assert_modality_unknown(build_visit(video_and_telephone), "VIDEOCONF and SNOMED telephone type concepts")

    one_concept = Factory.type_concept(
      Factory.coding(Factory::PARTICIPATION_MODE, Factory::VIDEOCONF),
      Factory.coding(Factory::PARTICIPATION_MODE, Factory::PHONE)
    )
    both_in_one = Factory.encounter(class_code: "VR", at_home: true, type_concepts: [ one_concept ])
    assert_modality_unknown(build_visit(both_in_one), "VIDEOCONF and PHONE in one type concept")
  end

  def test_h2_vr_phone_participation_mode_is_audio_only
    at_home = Factory.encounter(class_code: "VR", at_home: true, phone_mode_type: true)
    assert_single_line(build_visit(at_home), modality: :audio_only, place_of_service: "10", modifiers: [ "93" ])

    in_room = Factory.encounter(class_code: "VR", location_physical_type: "ro", phone_mode_type: true)
    assert_single_line(build_visit(in_room), modality: :audio_only, place_of_service: "02", modifiers: [ "93" ])
  end

  def test_h2_videoconf_outside_the_participation_mode_system_does_not_say_video
    concept = Factory.type_concept(Factory.coding("http://example.org/not-participation-mode", Factory::VIDEOCONF))
    enc = Factory.encounter(class_code: "VR", at_home: true, type_concepts: [ concept ])

    assert_modality_unknown(build_visit(enc), "VIDEOCONF in another system")
  end

  def test_h2_amb_with_a_remote_participation_type_is_unknown
    video = Factory.encounter(class_code: "AMB", video_type: true)
    assert_modality_unknown(build_visit(video), "AMB with a VIDEOCONF type")

    phone = Factory.encounter(class_code: "AMB", phone_mode_type: true)
    assert_modality_unknown(build_visit(phone), "AMB with a PHONE type")
  end

  def test_h2_amb_without_type_or_location_still_bills_in_person
    enc = Factory.encounter(class_code: "AMB")

    assert_single_line(build_visit(enc), modality: :in_person, place_of_service: "11", modifiers: [])
  end

  # H4: an identifier in the NPI system that is not a well-formed NPI does not
  # render. The line still builds, as it does for any missing rendering NPI.

  def test_h4_malformed_or_check_digit_failing_npi_does_not_render
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")

    [ "12345", "199999999X", "1999999993", "SYNTH-PROVIDER-NAME" ].each_with_index do |bad_npi, index|
      proc = Factory.procedure(id: "p-npi-#{index}", encounter_id: enc.fetch("id"), code: "90834",
                               npi: bad_npi, reason_condition_ids: [ "c1" ])
      charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ c1 ])

      assert_equal 1, charge_set.lines.length, bad_npi
      assert_nil charge_set.rendering_provider_npi, "expected no rendering NPI for #{bad_npi.inspect}"
      assert_equal [ [ :rendering_provider_missing, "Procedure/p-npi-#{index}" ] ], problem_tuples(charge_set),
                   bad_npi
      refute_includes charge_set.inspect, bad_npi
    end
  end

  def test_h4_valid_factory_npis_still_render
    enc = Factory.encounter
    c1 = Factory.condition(id: "c1", icd10: "F41.1")

    [ Factory::RENDERING_NPI, Factory::SECOND_RENDERING_NPI ].each do |npi|
      proc = Factory.procedure(id: "p-valid-npi", encounter_id: enc.fetch("id"), code: "90834",
                               npi: npi, reason_condition_ids: [ "c1" ])
      charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ c1 ])

      assert_equal npi, charge_set.rendering_provider_npi
      assert_empty charge_set.problems
    end
  end

  # -- issue #748 round 5 (brief items A–J; synthetic fixtures only) ----------

  # One completed procedure on `enc`. A nil reason list leaves reasonReference off.
  def visit_procedure(enc, id: "p1", code: "90837", reasons: [ "c1" ], **options)
    Factory.procedure(id: id, encounter_id: enc.fetch("id"), code: code,
                      reason_condition_ids: reasons, **options)
  end

  def f411
    Factory.condition(id: "c1", icd10: "F41.1")
  end

  def pointer_lists(charge_set)
    charge_set.lines.map(&:diagnosis_sequences)
  end

  # A: diagnoses on the encounter's list come first in rank order; diagnoses
  # only a reasonReference names follow in first-use order.

  def test_r5_a_encounter_principal_stays_first_when_a_later_line_uses_it
    enc = Factory.encounter(
      diagnosis: [
        Factory.encounter_diagnosis_ref("c1", rank: 1),
        Factory.encounter_diagnosis_ref("c2", rank: 2)
      ]
    )
    p1 = visit_procedure(enc, id: "p1", code: "90837", reasons: [ "c2" ])
    p2 = visit_procedure(enc, id: "p2", code: "90846", reasons: [])
    charge_set = build(
      encounter: enc,
      procedures: [ p1, p2 ],
      conditions: [ f411, Factory.condition(id: "c2", icd10: "F33.1") ]
    )

    assert_empty charge_set.problems
    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ], [ 2, "F33.1" ] ])
    assert_equal [ [ 2 ], [ 1 ] ], pointer_lists(charge_set)
  end

  def test_r5_a_reason_only_diagnoses_follow_encounter_diagnoses_in_first_use_order
    enc = Factory.encounter(
      diagnosis: [
        Factory.encounter_diagnosis_ref("c2", rank: 2),
        Factory.encounter_diagnosis_ref("c1", rank: 1)
      ]
    )
    p1 = visit_procedure(enc, id: "p1", code: "90837", reasons: [ "c4", "c2" ])
    p2 = visit_procedure(enc, id: "p2", code: "90846", reasons: [ "c3", "c1" ])
    charge_set = build(
      encounter: enc,
      procedures: [ p1, p2 ],
      conditions: [
        f411,
        Factory.condition(id: "c2", icd10: "F33.1"),
        Factory.condition(id: "c3", icd10: "F43.10"),
        Factory.condition(id: "c4", icd10: "F42.0")
      ]
    )

    assert_empty charge_set.problems
    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ], [ 2, "F33.1" ], [ 3, "F42.0" ], [ 4, "F43.10" ] ])
    assert_equal [ [ 3, 2 ], [ 4, 1 ] ], pointer_lists(charge_set)
  end

  def test_r5_a_encounter_diagnosis_no_billed_line_points_at_stays_off_the_claim
    enc = Factory.encounter(
      diagnosis: [
        Factory.encounter_diagnosis_ref("c1", rank: 1),
        Factory.encounter_diagnosis_ref("c2", rank: 2)
      ]
    )
    charge_set = build(
      encounter: enc,
      procedures: [ visit_procedure(enc, reasons: [ "c2" ]) ],
      conditions: [ f411, Factory.condition(id: "c2", icd10: "F33.1") ]
    )

    assert_empty charge_set.problems
    assert_diagnoses_exact(charge_set, [ [ 1, "F33.1" ] ])
    assert_equal [ [ 1 ] ], pointer_lists(charge_set)
  end

  # B: documented minutes are read as strictly as the serviced date.

  def period_minutes(start: "2026-08-15T14:00:00-07:00", finish:, **options)
    enc = Factory.encounter
    proc = visit_procedure(enc, performed_at: start, performed_end: finish, **options)
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ f411 ])
    assert_equal 1, charge_set.lines.length, "the line still builds: #{charge_set.problems.inspect}"
    charge_set.lines.first.documented_minutes
  end

  def test_r5_b_hour_24_period_end_gives_no_documented_minutes
    assert_nil period_minutes(finish: "2026-08-15T24:00:00-07:00")
  end

  def test_r5_b_zone_less_period_end_gives_no_documented_minutes
    assert_nil period_minutes(finish: "2026-08-15T22:00:00")
  end

  def test_r5_b_malformed_offset_on_period_end_gives_no_documented_minutes
    assert_nil period_minutes(finish: "2026-08-15T15:00:00-0700")
  end

  def test_r5_b_period_longer_than_a_day_gives_no_documented_minutes
    assert_nil period_minutes(finish: "2026-08-17T14:00:00-07:00"), "end two days later"
    assert_nil period_minutes(finish: "2026-08-16T14:01:00-07:00"), "1441 minutes"
  end

  def test_r5_b_period_of_exactly_a_day_gives_1440_minutes
    assert_equal 1440, period_minutes(finish: "2026-08-16T14:00:00-07:00")
  end

  def test_r5_b_period_end_not_after_start_gives_no_documented_minutes
    assert_nil period_minutes(finish: "2026-08-15T13:00:00-07:00"), "end before start"
    assert_nil period_minutes(finish: "2026-08-15T14:00:00-07:00"), "end equal to start"
  end

  def test_r5_b_date_only_period_start_gives_no_documented_minutes
    assert_nil period_minutes(start: "2026-08-15", finish: "2026-08-15T15:00:00-07:00")
  end

  # Amended in round 6 (item G): performed[x] is a choice, so a procedure that
  # carries both states no service date. performedDateTime no longer wins.
  def test_r5_b_performed_date_time_beside_a_period_is_serviced_date_missing
    {
      "the same instant as the period start" => "2026-08-15T14:00:00-07:00",
      "the same date as the period start" => "2026-08-15",
      "another date than the period start" => "2026-08-14T14:00:00-07:00"
    }.each do |label, performed_date_time|
      enc = Factory.encounter
      proc = visit_procedure(enc, performed_at: "2026-08-15T14:00:00-07:00",
                                  performed_end: "2026-08-15T15:00:00-07:00",
                                  performed_date_time: performed_date_time)
      charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ f411 ])

      assert_empty charge_set.lines, "performedDateTime at #{label}"
      assert_empty charge_set.diagnoses, "performedDateTime at #{label}"
      assert_equal [ [ :serviced_date_missing, "Procedure/p1" ] ], problem_tuples(charge_set),
                   "performedDateTime at #{label}"
    end
  end

  def test_r5_b_normal_period_gives_whole_minutes_floored
    assert_equal 60, period_minutes(finish: "2026-08-15T15:00:00-07:00")
    assert_equal 60, period_minutes(start: "2026-08-15T21:00:00Z", finish: "2026-08-15T15:00:00-07:00")
    assert_equal 59, period_minutes(finish: "2026-08-15T14:59:30-07:00")
  end

  # C: an element that is present in the wrong shape is not read as absent.

  def telephone_type
    Factory.type_concept(Factory.coding(Factory::SNOMED, Factory::TELEPHONE_ENCOUNTER))
  end

  def home_location
    Factory.location_entry(Factory.coding(Factory::LOCATION_PHYSICAL, "ho"), id: "loc-synth-home")
  end

  def test_r5_c_non_array_encounter_type_is_unknown_modality
    { "a Hash" => telephone_type, "a String" => Factory::TELEPHONE_ENCOUNTER }.each do |label, type|
      amb = Factory.encounter(class_code: "AMB").merge("type" => type)
      assert_modality_unknown(build_visit(amb), "AMB with type as #{label}")

      virtual = Factory.encounter(class_code: "VR", at_home: true).merge("type" => type)
      assert_modality_unknown(build_visit(virtual), "VR at home with type as #{label}")
    end
  end

  def test_r5_c_non_array_encounter_location_is_unknown_modality
    { "a Hash" => home_location, "a String" => "Location/loc-synth-home" }.each do |label, location|
      amb = Factory.encounter(class_code: "AMB").merge("location" => location)
      assert_modality_unknown(build_visit(amb), "AMB with location as #{label}")

      virtual = Factory.encounter(class_code: "VR", video_type: true).merge("location" => location)
      assert_modality_unknown(build_visit(virtual), "VR video with location as #{label}")
    end
  end

  def test_r5_c_non_array_reason_reference_is_unresolved_and_never_falls_back
    enc = Factory.encounter(diagnosis: [ Factory.encounter_diagnosis_ref("c1", rank: 1) ])
    { "a Hash" => { "reference" => "Condition/c1" }, "a String" => "Condition/c1" }.each do |label, reason|
      proc = visit_procedure(enc, reasons: []).merge("reasonReference" => reason)
      charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ f411 ])

      assert_empty charge_set.lines, "reasonReference as #{label}"
      assert_empty charge_set.diagnoses, "reasonReference as #{label}"
      assert_problems_include(charge_set, :diagnosis_unresolved, reference: "Procedure/p1")
    end
  end

  def test_r5_c_non_array_encounter_diagnosis_blocks_the_fallback
    entry = Factory.encounter_diagnosis_ref("c1", rank: 1)
    enc = Factory.encounter.merge("diagnosis" => entry)
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, reasons: []) ], conditions: [ f411 ])

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_include(charge_set, :no_diagnosis, reference: "Procedure/p1")
  end

  def test_r5_c_non_array_performer_gives_no_rendering_npi
    enc = Factory.encounter
    proc = visit_procedure(enc).merge("performer" => Factory.practitioner_performer)
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ f411 ])

    assert_equal 1, charge_set.lines.length
    assert_nil charge_set.rendering_provider_npi
    assert_problems_exact(charge_set, [ [ :rendering_provider_missing, "Procedure/p1" ] ])
  end

  def test_r5_c_non_array_coverage_extension_on_audio_only_is_invalid_modifier
    enc = Factory.encounter(class_code: "VR", at_home: true, audio_only_type: true)
    coverage = Factory.coverage(id: "cov-shape").merge("extension" => Factory.audio_only_extension("FQ"))
    charge_set = build_visit(enc, coverage: coverage)

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [ [ :audio_only_modifier_invalid, "Coverage/cov-shape" ] ])
  end

  # D: two Conditions with the same id make that id not billable.

  def duplicate_condition_lists
    {
      "F41.1 then Z00.00" => [ f411, Factory.condition(id: "c1", icd10: "Z00.00") ],
      "Z00.00 then F41.1" => [ Factory.condition(id: "c1", icd10: "Z00.00"), f411 ],
      "refuted then no verificationStatus" => [
        Factory.condition(id: "c1", icd10: "F41.1", verification_status: "refuted"), f411
      ],
      "no verificationStatus then refuted" => [
        f411, Factory.condition(id: "c1", icd10: "F41.1", verification_status: "refuted")
      ]
    }
  end

  def assert_duplicate_condition_blocks(charge_set, label)
    assert_empty charge_set.lines, label
    assert_empty charge_set.diagnoses, label
    assert_equal [ [ :diagnosis_not_billable, "Condition/c1" ], [ :no_diagnosis, "Procedure/p1" ] ],
                 problem_tuples(charge_set), label
  end

  def test_r5_d_duplicate_condition_id_is_not_billable_through_reason_reference
    enc = Factory.encounter
    duplicate_condition_lists.each do |label, conditions|
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, reasons: [ "c1" ]) ],
                         conditions: conditions)

      assert_duplicate_condition_blocks(charge_set, "reasonReference, #{label}")
    end
  end

  def test_r5_d_duplicate_condition_id_is_not_billable_through_the_fallback
    enc = Factory.encounter(diagnosis: [ Factory.encounter_diagnosis_ref("c1", rank: 1) ])
    duplicate_condition_lists.each do |label, conditions|
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, reasons: []) ],
                         conditions: conditions)

      assert_duplicate_condition_blocks(charge_set, "fallback, #{label}")
    end
  end

  # E: two or more encounter diagnoses with no rank at all state no principal.

  def test_r5_e_several_unranked_encounter_diagnoses_block_the_fallback
    enc = Factory.encounter(
      id: "enc-r5e",
      diagnosis: [ Factory.encounter_diagnosis_ref("c2"), Factory.encounter_diagnosis_ref("c1") ]
    )
    charge_set = build(
      encounter: enc,
      procedures: [ visit_procedure(enc, reasons: []) ],
      conditions: [ f411, Factory.condition(id: "c2", icd10: "F33.1") ]
    )

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [
      [ :diagnosis_rank_ambiguous, "Encounter/enc-r5e" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])
  end

  # Amended in round 8 (continue): no stated rank 1 is no principal.
  # Was test_r5_e_one_unranked_encounter_diagnosis_still_bills.
  def test_r5_e_one_unranked_encounter_diagnosis_no_longer_bills
    enc = Factory.encounter(id: "enc-r5e", diagnosis: [ Factory.encounter_diagnosis_ref("c1") ])
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, reasons: []) ], conditions: [ f411 ])

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [
      [ :diagnosis_principal_missing, "Encounter/enc-r5e" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])
  end

  # Amended in round 7 (brief item B): two unranked entries beside a ranked
  # one are ambiguous. Was ..._partially_ranked_list_keeps_the_lowest_positive_rank_as_principal.
  def test_r5_e_two_unranked_entries_beside_a_ranked_one_block_the_fallback
    enc = Factory.encounter(
      id: "enc-r5e",
      diagnosis: [
        Factory.encounter_diagnosis_ref("c2"),
        Factory.encounter_diagnosis_ref("c3"),
        Factory.encounter_diagnosis_ref("c1", rank: 2)
      ]
    )
    charge_set = build(
      encounter: enc,
      procedures: [ visit_procedure(enc, reasons: []) ],
      conditions: [
        f411,
        Factory.condition(id: "c2", icd10: "F33.1"),
        Factory.condition(id: "c3", icd10: "F43.10")
      ]
    )

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [
      [ :diagnosis_rank_ambiguous, "Encounter/enc-r5e" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])
  end

  # F: only the HL7 R4 location-physical-type codes state a place.

  def physical(code)
    Factory.coding(Factory::LOCATION_PHYSICAL, code)
  end

  def test_r5_f_unknown_location_physical_type_code_with_vr_is_unknown
    %w[zz HO].each do |code|
      video = Factory.encounter(class_code: "VR", video_type: true, location_physical_type: code)
      assert_modality_unknown(build_visit(video), "VR video with physical type #{code.inspect}")

      audio = Factory.encounter(class_code: "VR", audio_only_type: true, location_physical_type: code)
      assert_modality_unknown(build_visit(audio), "VR audio-only with physical type #{code.inspect}")
    end
  end

  def test_r5_f_unknown_location_physical_type_code_with_amb_is_unknown
    %w[zz HO].each do |code|
      enc = Factory.encounter(class_code: "AMB", location_physical_type: code)

      assert_modality_unknown(build_visit(enc), "AMB with physical type #{code.inspect}")
    end
  end

  def test_r5_f_unknown_code_on_one_eligible_location_beside_a_room_is_unknown
    locations = [
      Factory.location_entry(physical("ro")),
      Factory.location_entry(physical("zz"), id: "loc-synth-other")
    ]
    enc = Factory.encounter(class_code: "VR", video_type: true, locations: locations)

    assert_modality_unknown(build_visit(enc), "VR video with a room and an unknown physical type")
  end

  def test_r5_f_every_r4_location_physical_type_code_states_a_place
    %w[si bu wi wa lvl co ro bd ve ca rd area jdn].each do |code|
      enc = Factory.encounter(class_code: "VR", video_type: true, location_physical_type: code)
      charge_set = build_visit(enc)

      assert_equal [ "02" ], charge_set.lines.map(&:place_of_service), code
      assert_empty charge_set.problems, code
    end

    home = Factory.encounter(class_code: "VR", video_type: true, location_physical_type: "ho")
    assert_single_line(build_visit(home), modality: :telehealth_patient_home, place_of_service: "10",
                                          modifiers: [ "95" ])
  end

  # G: eligible locations stating both home and another place contradict.

  def test_r5_g_home_and_another_place_on_eligible_locations_is_unknown
    [ %w[bu ho], %w[ho bu] ].each do |codes|
      locations = codes.map { |code| Factory.location_entry(physical(code), id: "loc-synth-#{code}") }
      video = Factory.encounter(class_code: "VR", video_type: true, locations: locations)
      assert_modality_unknown(build_visit(video), "VR video with locations #{codes.inspect}")

      audio = Factory.encounter(class_code: "VR", audio_only_type: true, locations: locations)
      assert_modality_unknown(build_visit(audio), "VR audio-only with locations #{codes.inspect}")
    end
  end

  def test_r5_g_consistent_eligible_locations_still_bill
    both_home = [ "loc-synth-home-a", "loc-synth-home-b" ].map do |id|
      Factory.location_entry(physical("ho"), id: id)
    end
    home = Factory.encounter(class_code: "VR", video_type: true, locations: both_home)
    assert_single_line(build_visit(home), modality: :telehealth_patient_home, place_of_service: "10",
                                          modifiers: [ "95" ])

    elsewhere = Factory.encounter(
      class_code: "VR", video_type: true,
      locations: [ Factory.location_entry(physical("bu"), id: "loc-synth-bu"), Factory.location_entry(physical("ro")) ]
    )
    assert_single_line(build_visit(elsewhere), modality: :telehealth_other, place_of_service: "02",
                                               modifiers: [ "95" ])
  end

  def test_r5_g_planned_location_does_not_contradict_an_eligible_one
    planned_home = Factory.encounter(
      class_code: "VR", video_type: true,
      locations: [
        Factory.location_entry(physical("bu"), status: "active", id: "loc-synth-bu"),
        Factory.location_entry(physical("ho"), status: "planned", id: "loc-synth-home")
      ]
    )
    assert_single_line(build_visit(planned_home), modality: :telehealth_other, place_of_service: "02",
                                                  modifiers: [ "95" ])

    planned_building = Factory.encounter(
      class_code: "VR", video_type: true,
      locations: [
        Factory.location_entry(physical("bu"), status: "planned", id: "loc-synth-bu"),
        Factory.location_entry(physical("ho"), status: "completed", id: "loc-synth-home")
      ]
    )
    assert_single_line(build_visit(planned_building), modality: :telehealth_patient_home, place_of_service: "10",
                                                      modifiers: [ "95" ])
  end

  # H: every Practitioner performer on a procedure must resolve to a valid NPI.

  def npi_identifier(value)
    { "system" => Factory::NPI, "value" => value }
  end

  def practitioner(reference, *npis)
    Factory.practitioner_performer_with_identifiers(
      reference: reference, identifiers: npis.map { |npi| npi_identifier(npi) }
    )
  end

  def build_performers(performers)
    enc = Factory.encounter
    build(encounter: enc, procedures: [ visit_procedure(enc, performers: performers) ], conditions: [ f411 ])
  end

  def test_r5_h_practitioner_without_an_npi_beside_one_with_an_npi_is_unresolved
    [
      [ Factory.practitioner_performer(reference: "Practitioner/pr-a"),
        practitioner("Practitioner/pr-b", Factory::SECOND_RENDERING_NPI) ],
      [ practitioner("Practitioner/pr-b", Factory::SECOND_RENDERING_NPI),
        Factory.practitioner_performer(reference: "Practitioner/pr-a") ]
    ].each do |performers|
      charge_set = build_performers(performers)

      assert_equal 1, charge_set.lines.length
      assert_nil charge_set.rendering_provider_npi
      assert_problems_exact(charge_set, [ [ :rendering_provider_missing, "Procedure/p1" ] ])
    end
  end

  def test_r5_h_practitioner_with_a_bad_check_digit_beside_a_valid_one_is_unresolved
    bad_npi = "1234567890"
    charge_set = build_performers(
      [ practitioner("Practitioner/pr-a", bad_npi),
        practitioner("Practitioner/pr-b", Factory::SECOND_RENDERING_NPI) ]
    )

    assert_equal 1, charge_set.lines.length
    assert_nil charge_set.rendering_provider_npi
    assert_problems_exact(charge_set, [ [ :rendering_provider_missing, "Procedure/p1" ] ])
    refute_includes charge_set.inspect, bad_npi
  end

  def test_r5_h_one_actor_with_two_distinct_valid_npis_is_multiple_rendering_providers
    [
      [ Factory::RENDERING_NPI, Factory::SECOND_RENDERING_NPI ],
      [ Factory::SECOND_RENDERING_NPI, Factory::RENDERING_NPI ]
    ].each do |npis|
      charge_set = build_performers([ practitioner("Practitioner/pr-a", *npis) ])

      assert_equal 1, charge_set.lines.length
      assert_nil charge_set.rendering_provider_npi, npis.inspect
      assert_problems_exact(charge_set, [ [ :multiple_rendering_providers, nil ] ])
    end
  end

  def test_r5_h_one_actor_with_the_same_npi_twice_renders
    charge_set = build_performers(
      [ practitioner("Practitioner/pr-a", Factory::RENDERING_NPI, Factory::RENDERING_NPI) ]
    )

    assert_equal Factory::RENDERING_NPI, charge_set.rendering_provider_npi
    assert_empty charge_set.problems
  end

  def test_r5_h_non_practitioner_performers_are_still_ignored
    without_npi = { "actor" => { "reference" => "Organization/org-synth-1", "type" => "Organization" } }
    [ Factory.organization_performer(npi: Factory::SECOND_RENDERING_NPI), without_npi ].each do |organization|
      charge_set = build_performers(
        [ organization, practitioner("Practitioner/pr-a", Factory::RENDERING_NPI) ]
      )

      assert_equal Factory::RENDERING_NPI, charge_set.rendering_provider_npi
      assert_empty charge_set.problems
    end
  end

  # I: the audio-only modifier override must be one well-formed valueCode.

  def build_audio_visit(extensions)
    enc = Factory.encounter(class_code: "VR", at_home: true, audio_only_type: true)
    build_visit(enc, coverage: Factory.coverage(id: "cov-r5i").merge("extension" => extensions))
  end

  def assert_audio_modifier_invalid(charge_set, label)
    assert_empty charge_set.lines, label
    assert_empty charge_set.diagnoses, label
    assert_equal [ [ :audio_only_modifier_invalid, "Coverage/cov-r5i" ] ], problem_tuples(charge_set), label
  end

  def test_r5_i_two_distinct_audio_only_modifier_extensions_are_invalid
    [ %w[FQ 93], %w[93 FQ], [ "FQ", "bad!" ], [ "bad!", "FQ" ] ].each do |values|
      charge_set = build_audio_visit(values.map { |value| Factory.audio_only_extension(value) })

      assert_audio_modifier_invalid(charge_set, values.inspect)
      refute_includes charge_set.inspect, "bad!"
    end
  end

  def test_r5_i_the_same_audio_only_modifier_twice_is_one_value
    charge_set = build_audio_visit([ Factory.audio_only_extension("FQ"), Factory.audio_only_extension("FQ") ])

    assert_single_line(charge_set, modality: :audio_only, place_of_service: "10", modifiers: [ "FQ" ])
  end

  def test_r5_i_audio_only_modifier_in_value_string_is_invalid
    charge_set = build_audio_visit([ Factory.audio_only_extension("FQ", key: "valueString") ])

    assert_audio_modifier_invalid(charge_set, "valueString FQ")
  end

  def test_r5_i_non_string_audio_only_modifier_value_code_is_invalid
    charge_set = build_audio_visit([ Factory.audio_only_extension(93) ])

    assert_audio_modifier_invalid(charge_set, "valueCode Integer 93")
  end

  # J: low items.

  def mode_type(code)
    Factory.type_concept(Factory.coding(Factory::PARTICIPATION_MODE, code))
  end

  def test_r5_j_amb_with_a_participation_mode_other_than_physical_is_unknown
    %w[REMOTE DICTATE].each do |code|
      enc = Factory.encounter(class_code: "AMB", type_concepts: [ mode_type(code) ])

      assert_modality_unknown(build_visit(enc), "AMB with participation mode #{code}")
    end
  end

  def test_r5_j_amb_with_physical_participation_mode_bills_in_person
    enc = Factory.encounter(class_code: "AMB", type_concepts: [ mode_type("PHYSICAL") ])

    assert_single_line(build_visit(enc), modality: :in_person, place_of_service: "11", modifiers: [])
  end

  def test_r5_j_vr_with_only_remote_participation_mode_is_unknown
    enc = Factory.encounter(class_code: "VR", at_home: true, type_concepts: [ mode_type("REMOTE") ])

    assert_modality_unknown(build_visit(enc), "VR at home with only REMOTE")
  end

  def test_r5_j_procedure_without_any_cpt_or_hcpcs_coding_is_procedure_code_missing
    enc = Factory.encounter
    base = visit_procedure(enc)
    {
      "no code" => base.reject { |key, _value| key == "code" },
      "only a SNOMED coding" => visit_procedure(
        enc, code_codings: [ Factory.coding(Factory::SNOMED, "76168009") ]
      ),
      "a bare non-CPT coding on code" => base.merge(
        "code" => Factory.coding("http://example.org/local-codes", "90837")
      )
    }.each do |label, proc|
      charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ f411 ],
                         price_list: refute_price_list_called)

      assert_empty charge_set.lines, label
      assert_empty charge_set.diagnoses, label
      assert_equal [ [ :procedure_code_missing, "Procedure/p1" ] ], problem_tuples(charge_set), label
    end
  end

  def test_r5_j_real_cpt_code_outside_the_charge_set_stays_code_not_in_charge_set
    enc = Factory.encounter
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, code: "99213") ], conditions: [ f411 ])

    assert_empty charge_set.lines
    assert_problems_exact(charge_set, [ [ :code_not_in_charge_set, "Procedure/p1" ] ])
  end

  def test_r5_j_non_string_cpt_code_beside_a_cpt_code_is_ambiguous
    enc = Factory.encounter
    [
      [ { "system" => Factory::CPT, "code" => 99_213 }, Factory.coding(Factory::CPT, "90837") ],
      [ Factory.coding(Factory::CPT, "90837"), { "system" => Factory::CPT, "code" => 99_213 } ]
    ].each do |codings|
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, code_codings: codings) ],
                         conditions: [ f411 ])

      assert_empty charge_set.lines
      assert_empty charge_set.diagnoses
      assert_problems_exact(charge_set, [ [ :procedure_code_ambiguous, "Procedure/p1" ] ])
    end
  end

  def test_r5_j_absolute_encounter_reference_on_another_server_is_not_in_encounter
    enc = Factory.encounter
    proc = visit_procedure(enc).merge(
      "encounter" => { "reference" => "https://other.example/fhir/Encounter/#{enc.fetch('id')}" }
    )
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ f411 ])

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [ [ :procedure_not_in_encounter, "Procedure/p1" ] ])
  end

  def test_r5_j_set_rendering_npi_is_nil_when_one_line_has_no_npi
    enc = Factory.encounter
    with_npi = visit_procedure(enc, id: "p1", code: "90837")
    without_npi = visit_procedure(enc, id: "p2", code: "90846", npi: nil)
    charge_set = build(encounter: enc, procedures: [ with_npi, without_npi ], conditions: [ f411 ])

    assert_equal 2, charge_set.lines.length
    assert_nil charge_set.rendering_provider_npi
    assert_problems_exact(charge_set, [ [ :rendering_provider_missing, "Procedure/p2" ] ])
  end

  # -- issue #748 round 6 (brief items A–G; synthetic fixtures only) ----------
  #
  # A fact that is present in the wrong shape is never absent, one level below
  # the container as well: an array element that is not a Hash, a reference
  # that is not a readable relative reference, a code that is not a non-empty
  # String, a status that is not a String.

  # A: a performer the builder cannot classify leaves the line's NPI unresolved.

  def rendering_practitioner
    practitioner("Practitioner/a", Factory::RENDERING_NPI)
  end

  def assert_rendering_unresolved(charge_set, label)
    assert_equal 1, charge_set.lines.length, label
    assert_nil charge_set.rendering_provider_npi, label
    assert_equal [ [ :rendering_provider_missing, "Procedure/p1" ] ], problem_tuples(charge_set), label
  end

  def test_r6_a_absolute_practitioner_reference_beside_a_practitioner_is_unresolved
    absolute = practitioner("https://ehr.example/fhir/Practitioner/z", Factory::SECOND_RENDERING_NPI)
    {
      "absolute reference first" => [ absolute, rendering_practitioner ],
      "absolute reference last" => [ rendering_practitioner, absolute ]
    }.each do |label, performers|
      assert_rendering_unresolved(build_performers(performers), label)
    end
  end

  def test_r6_a_blank_or_non_string_actor_reference_beside_a_practitioner_is_unresolved
    [ "", 42, [ "Practitioner/z" ] ].each do |reference|
      unreadable = practitioner(reference, Factory::SECOND_RENDERING_NPI)
      charge_set = build_performers([ unreadable, rendering_practitioner ])

      assert_rendering_unresolved(charge_set, "actor reference #{reference.inspect}")
    end
  end

  def test_r6_a_performer_entry_that_is_not_a_hash_beside_a_practitioner_is_unresolved
    [ "Practitioner/z", 7, nil, [ rendering_practitioner ] ].each do |entry|
      assert_rendering_unresolved(build_performers([ entry, rendering_practitioner ]),
                                  "performer entry #{entry.class}")
      assert_rendering_unresolved(build_performers([ rendering_practitioner, entry ]),
                                  "performer entry #{entry.class} last")
    end
  end

  def test_r6_a_performer_actor_that_is_not_a_hash_beside_a_practitioner_is_unresolved
    actor = Factory.performer_actor(Factory::SECOND_RENDERING_NPI)
    [ "Practitioner/z", 7, [ actor ] ].each do |wrong_shape|
      charge_set = build_performers([ { "actor" => wrong_shape }, rendering_practitioner ])

      assert_rendering_unresolved(charge_set, "actor as #{wrong_shape.class}")
    end
  end

  def test_r6_a_readable_non_practitioner_reference_is_still_ignored
    organization = {
      "actor" => {
        "reference" => "Organization/o1",
        "identifier" => [ npi_identifier(Factory::SECOND_RENDERING_NPI) ]
      }
    }
    [ [ organization, rendering_practitioner ], [ rendering_practitioner, organization ] ].each do |performers|
      charge_set = build_performers(performers)

      assert_equal Factory::RENDERING_NPI, charge_set.rendering_provider_npi
      assert_empty charge_set.problems
    end
  end

  # B: an Encounter.diagnosis element the builder cannot read blocks the
  # fallback. It is not skipped to promote the next entry.

  # One 90837 "p1" with no reasonReference, so only the encounter list can
  # supply its diagnosis. c1 is F41.1 and c2 is F32.1.
  def build_fallback_visit(diagnosis)
    enc = Factory.encounter(diagnosis: diagnosis)
    build(encounter: enc, procedures: [ visit_procedure(enc, reasons: []) ],
          conditions: [ f411, Factory.condition(id: "c2", icd10: "F32.1") ])
  end

  def assert_fallback_blocked(charge_set, label)
    assert_empty charge_set.lines, label
    assert_empty charge_set.diagnoses, label
    assert_problems_include(charge_set, :no_diagnosis, reference: "Procedure/p1")
  end

  def test_r6_b_non_hash_encounter_diagnosis_element_blocks_the_fallback
    c2 = Factory.encounter_diagnosis_ref("c2")
    {
      "a String before the entry" => [ "Condition/c1", c2 ],
      "a String after the entry" => [ c2, "Condition/c1" ],
      "nil and an Integer before a ranked entry" => [ nil, 7, Factory.encounter_diagnosis_ref("c2", rank: 3) ],
      "an Array wrapping an entry" => [ [ Factory.encounter_diagnosis_ref("c1", rank: 2) ],
                                        Factory.encounter_diagnosis_ref("c2", rank: 1) ]
    }.each do |label, diagnosis|
      assert_fallback_blocked(build_fallback_visit(diagnosis), label)
    end
  end

  def test_r6_b_unreadable_encounter_diagnosis_condition_reference_blocks_the_fallback
    principal = Factory.encounter_diagnosis_ref("c2", rank: 1)
    {
      "an absolute URL" => { "reference" => "https://ehr.example/fhir/Condition/c1" },
      "an empty String" => { "reference" => "" },
      "an Integer" => { "reference" => 42 },
      "another resource type" => { "reference" => "Observation/o1" },
      "condition as a String" => "Condition/c1"
    }.each do |label, condition|
      charge_set = build_fallback_visit([ principal, { "condition" => condition, "rank" => 2 } ])

      assert_fallback_blocked(charge_set, "condition reference as #{label}")
    end
  end

  # C: one rule for every coded lookup. A coding in the required system whose
  # code is not a non-empty String, or a non-Hash element of `coding`, makes
  # the concept ambiguous.

  def malformed_mode_type_concepts
    mode = Factory::PARTICIPATION_MODE
    {
      "a String type element" => Factory::VIDEOCONF,
      "a String coding element" => { "coding" => [ Factory::VIDEOCONF ] },
      "an Integer code" => Factory.type_concept(Factory.coding(mode, 123)),
      "a coding with no code" => Factory.type_concept({ "system" => mode }),
      "an Array code" => Factory.type_concept(Factory.coding(mode, [ Factory::VIDEOCONF ]))
    }
  end

  def test_r6_c_malformed_encounter_type_with_amb_is_unknown
    malformed_mode_type_concepts.each do |label, concept|
      enc = Factory.encounter(class_code: "AMB", type_concepts: [ concept ])

      assert_modality_unknown(build_visit(enc), "AMB with #{label}")
    end
  end

  def test_r6_c_malformed_second_encounter_type_beside_videoconf_with_vr_at_home_is_unknown
    malformed_mode_type_concepts.each do |label, concept|
      enc = Factory.encounter(class_code: "VR", at_home: true, video_type: true, type_concepts: [ concept ])

      assert_modality_unknown(build_visit(enc), "VR VIDEOCONF at home with #{label}")
    end
  end

  def test_r6_c_malformed_icd10_coding_beside_a_code_is_not_billable
    icd = Factory::ICD10
    good = Factory.coding(icd, "F41.1")
    {
      "an Integer code first" => [ Factory.coding(icd, 41), good ],
      "an Integer code last" => [ good, Factory.coding(icd, 41) ],
      "a coding with no code" => [ good, { "system" => icd } ],
      "an empty code" => [ good, Factory.coding(icd, "") ],
      "a String coding element" => [ "F41.1", good ]
    }.each do |label, codings|
      enc = Factory.encounter
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc) ],
                         conditions: [ Factory.condition(id: "c1", code_codings: codings) ])

      assert_empty charge_set.lines, label
      assert_empty charge_set.diagnoses, label
      assert_equal [ [ :diagnosis_not_billable, "Condition/c1" ], [ :no_diagnosis, "Procedure/p1" ] ],
                   problem_tuples(charge_set), label
    end
  end

  # D: an Encounter.location element the builder cannot read makes the place
  # unknown.

  def test_r6_d_malformed_encounter_location_with_amb_is_unknown
    {
      "a String location element" => [ "home" ],
      "physicalType as an Array" => [ { "physicalType" => [ { "coding" => [ physical("ho") ] } ] } ],
      "a non-String status" => [ Factory.location_entry(physical("ho"), status: 123) ],
      "a nil physical type code" => [ Factory.location_entry(physical(nil)) ],
      "a String physical type coding element" => [ { "physicalType" => { "coding" => [ "ho" ] } } ]
    }.each do |label, locations|
      enc = Factory.encounter(class_code: "AMB", locations: locations)

      assert_modality_unknown(build_visit(enc), "AMB with #{label}")
    end
  end

  def test_r6_d_non_string_physical_type_code_beside_a_home_location_with_vr_is_unknown
    other = Factory.location_entry(physical(42), id: "loc-synth-other")
    [ [ home_location, other ], [ other, home_location ] ].each do |locations|
      enc = Factory.encounter(class_code: "VR", video_type: true, locations: locations)

      assert_modality_unknown(build_visit(enc), "VR video at home beside an Integer physical type code")
    end
  end

  def test_r6_d_string_physical_type_beside_a_room_location_with_vr_is_unknown
    building = { "location" => { "reference" => "Location/loc-synth-bu" }, "physicalType" => "bu" }
    room = Factory.location_entry(physical("ro"))
    [ [ building, room ], [ room, building ] ].each do |locations|
      enc = Factory.encounter(class_code: "VR", video_type: true, locations: locations)

      assert_modality_unknown(build_visit(enc), "VR video in a room beside a String physicalType")
    end
  end

  # E: a top-level input in the wrong shape is a named problem, not an empty
  # input.

  def test_r6_e_procedures_that_are_not_an_array_are_procedures_malformed
    enc = Factory.encounter
    { "a single Procedure Hash" => visit_procedure(enc), "nil" => nil }.each do |label, procedures|
      charge_set = build(encounter: enc, procedures: procedures, conditions: [ f411 ],
                         price_list: refute_price_list_called)

      assert_empty charge_set.lines, "procedures as #{label}"
      assert_empty charge_set.diagnoses, "procedures as #{label}"
      assert_equal [ [ :procedures_malformed, nil ] ], problem_tuples(charge_set), "procedures as #{label}"
    end
  end

  def test_r6_e_empty_procedures_array_stays_an_empty_set_without_a_problem
    charge_set = build(encounter: Factory.encounter, procedures: [], conditions: [ f411 ])

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_empty charge_set.problems
  end

  def test_r6_e_coverage_that_is_not_a_hash_is_coverage_malformed
    {
      "an Array wrapping a Coverage" => [ Factory.coverage ],
      "a String" => "Coverage/cov-synth-1"
    }.each do |label, coverage|
      charge_set = build_visit(Factory.encounter, coverage: coverage)

      assert_empty charge_set.lines, "coverage as #{label}"
      assert_empty charge_set.diagnoses, "coverage as #{label}"
      assert_equal [ [ :coverage_malformed, nil ] ], problem_tuples(charge_set), "coverage as #{label}"
      refute_includes charge_set.inspect, "MEMBER-SYNTH-999"
    end
  end

  def test_r6_e_conditions_that_are_not_an_array_stay_fail_closed
    enc = Factory.encounter
    { "a single Condition Hash" => f411, "nil" => nil }.each do |label, conditions|
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc) ], conditions: conditions)

      assert_empty charge_set.lines, "conditions as #{label}"
      assert_empty charge_set.diagnoses, "conditions as #{label}"
      assert_equal [ [ :diagnosis_unresolved, "Condition/c1" ], [ :no_diagnosis, "Procedure/p1" ] ],
                   problem_tuples(charge_set), "conditions as #{label}"
    end
  end

  # F: encounter ranks that state no principal impose no claim order. Claim
  # diagnoses then follow first-use order across billed lines.

  # p1 names c2 (F41.1) and p2 names c1 (F32.1): first use is the reverse of
  # the encounter list's array order.
  def build_cross_reasoned_visit(diagnosis)
    enc = Factory.encounter(id: "enc-r6f", diagnosis: diagnosis)
    build(
      encounter: enc,
      procedures: [
        visit_procedure(enc, id: "p1", code: "90837", reasons: [ "c2" ]),
        visit_procedure(enc, id: "p2", code: "90846", reasons: [ "c1" ])
      ],
      conditions: [ Factory.condition(id: "c1", icd10: "F32.1"), Factory.condition(id: "c2", icd10: "F41.1") ]
    )
  end

  def assert_first_use_order(charge_set, label)
    assert_equal [ [ 1, "F41.1" ], [ 2, "F32.1" ] ], diagnosis_tuples(charge_set), label
    assert_equal [ [ 1 ], [ 2 ] ], pointer_lists(charge_set), label
  end

  def test_r6_f_unranked_encounter_diagnoses_impose_no_claim_order
    charge_set = build_cross_reasoned_visit(
      [ Factory.encounter_diagnosis_ref("c1"), Factory.encounter_diagnosis_ref("c2") ]
    )

    assert_first_use_order(charge_set, "both unranked")
    assert_problems_exact(charge_set, [ [ :diagnosis_rank_ambiguous, "Encounter/enc-r6f" ] ])
  end

  def test_r6_f_duplicate_encounter_diagnosis_ranks_impose_no_claim_order
    charge_set = build_cross_reasoned_visit(
      [ Factory.encounter_diagnosis_ref("c1", rank: 1), Factory.encounter_diagnosis_ref("c2", rank: 1) ]
    )

    assert_first_use_order(charge_set, "both rank 1")
    assert_problems_exact(charge_set, [ [ :diagnosis_rank_ambiguous, "Encounter/enc-r6f" ] ])
  end

  def test_r6_f_invalid_encounter_diagnosis_rank_imposes_no_claim_order
    charge_set = build_cross_reasoned_visit(
      [ Factory.encounter_diagnosis_ref("c1", rank: 2), Factory.encounter_diagnosis_ref("c2", rank: "1") ]
    )

    assert_first_use_order(charge_set, "c2 with a String rank")
    assert_problems_exact(charge_set, [ [ :diagnosis_rank_invalid, "Condition/c2" ] ])
  end

  # G: low items.

  def test_r6_g_impossible_calendar_date_on_period_end_gives_no_documented_minutes
    assert_nil period_minutes(start: "2026-03-01T23:50:00Z", finish: "2026-02-30T00:50:00Z")
  end

  # An impossible start is no service date either, so there is no line to
  # carry documented minutes.
  def test_r6_g_impossible_calendar_date_on_period_start_is_serviced_date_missing
    enc = Factory.encounter
    proc = visit_procedure(enc, performed_at: "2026-02-30T00:50:00Z", performed_end: "2026-03-02T01:40:00Z")
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ f411 ])

    assert_empty charge_set.lines
    assert_problems_exact(charge_set, [ [ :serviced_date_missing, "Procedure/p1" ] ])
  end

  def test_r6_g_second_60_on_period_end_gives_no_documented_minutes
    assert_nil period_minutes(finish: "2026-08-15T14:59:60-07:00")
  end

  def test_r6_g_period_shorter_than_a_minute_gives_no_documented_minutes
    assert_nil period_minutes(finish: "2026-08-15T14:00:30-07:00")
  end

  def test_r6_g_verification_status_with_non_array_coding_is_not_billable
    enc = Factory.encounter
    cond = f411.merge(
      "verificationStatus" => {
        "system" => Factory::CONDITION_VERIFICATION, "code" => "confirmed", "coding" => "refuted"
      }
    )
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc) ], conditions: [ cond ])

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [
      [ :diagnosis_not_billable, "Condition/c1" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])
  end

  def test_r6_g_icd10_code_that_is_not_shaped_like_a_code_is_not_billable
    enc = Factory.encounter
    [ "not a code", "SYNTH free text", "f41.1" ].each do |text|
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc) ],
                         conditions: [ Factory.condition(id: "c1", icd10: text) ])

      assert_empty charge_set.lines, text
      assert_empty charge_set.diagnoses, text
      assert_equal [ [ :diagnosis_not_billable, "Condition/c1" ], [ :no_diagnosis, "Procedure/p1" ] ],
                   problem_tuples(charge_set), text
      refute_includes charge_set.inspect, text
    end
  end

  def test_r6_g_icd10_code_that_is_not_shaped_like_a_code_stays_off_a_claim_another_line_bills
    enc = Factory.encounter
    charge_set = build(
      encounter: enc,
      procedures: [
        visit_procedure(enc, id: "p1", code: "90837", reasons: [ "c-text" ]),
        visit_procedure(enc, id: "p2", code: "90846", reasons: [ "c1" ])
      ],
      conditions: [ Factory.condition(id: "c-text", icd10: "SYNTH free text"), f411 ]
    )

    assert_equal [ "90846" ], charge_set.lines.map(&:procedure_code)
    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ] ])
    assert_problems_exact(charge_set, [
      [ :diagnosis_not_billable, "Condition/c-text" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])
    refute_includes charge_set.inspect, "SYNTH free text"
  end

  def test_r6_g_well_shaped_icd10_codes_bill
    enc = Factory.encounter
    %w[F41.1 F32.A Z00.00].each do |code|
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc) ],
                         conditions: [ Factory.condition(id: "c1", icd10: code) ])

      assert_equal 1, charge_set.lines.length, code
      assert_diagnoses_exact(charge_set, [ [ 1, code ] ])
      assert_empty charge_set.problems, code
    end
  end

  def test_r6_g_one_actor_with_an_invalid_and_a_valid_npi_is_unresolved
    bad_npi = "1234567890"
    [ [ bad_npi, Factory::RENDERING_NPI ], [ Factory::RENDERING_NPI, bad_npi ] ].each do |npis|
      charge_set = build_performers([ practitioner("Practitioner/a", *npis) ])

      assert_rendering_unresolved(charge_set, npis.inspect)
      refute_includes charge_set.inspect, bad_npi
    end
  end

  def test_r6_g_float_encounter_diagnosis_rank_is_invalid
    charge_set = build_fallback_visit([ Factory.encounter_diagnosis_ref("c1", rank: 1.0) ])

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [
      [ :diagnosis_rank_invalid, "Condition/c1" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])
  end

  # -- issue #748 round 7 (amendment 4, brief items A–F; synthetic fixtures only)

  # A: an Encounter.diagnosis entry the builder cannot read is named. It
  # blocks the fallback and the encounter list imposes no claim order.

  # Ranked a (F33.1) and b (F41.1), then `entry`.
  def encounter_with_unreadable_diagnosis(entry)
    Factory.encounter(
      id: "enc-r7a",
      diagnosis: [ Factory.encounter_diagnosis_ref("a", rank: 1), Factory.encounter_diagnosis_ref("b", rank: 2),
                   entry ]
    )
  end

  def unreadable_diagnosis_entries
    {
      "a Procedure reference" => { "condition" => { "reference" => "Procedure/px" }, "rank" => 3 },
      "an absolute URL" => { "condition" => { "reference" => "https://ehr.example/fhir/Condition/c9" }, "rank" => 3 },
      "a String entry" => "Condition/c9"
    }
  end

  def conditions_a_and_b
    [ Factory.condition(id: "a", icd10: "F33.1"), Factory.condition(id: "b", icd10: "F41.1") ]
  end

  def test_r7_a_unreadable_encounter_diagnosis_entry_is_named_and_imposes_no_claim_order
    unreadable_diagnosis_entries.each do |label, entry|
      enc = encounter_with_unreadable_diagnosis(entry)
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, reasons: %w[b a]) ],
                         conditions: conditions_a_and_b)

      assert_equal [ [ 1, "F41.1" ], [ 2, "F33.1" ] ], diagnosis_tuples(charge_set), label
      assert_equal [ [ 1, 2 ] ], pointer_lists(charge_set), label
      assert_equal [ [ :encounter_diagnosis_unreadable, "Encounter/enc-r7a" ] ], problem_tuples(charge_set), label
    end
  end

  def test_r7_a_unreadable_encounter_diagnosis_entry_blocks_the_fallback
    unreadable_diagnosis_entries.each do |label, entry|
      enc = encounter_with_unreadable_diagnosis(entry)
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, reasons: []) ],
                         conditions: conditions_a_and_b)

      assert_empty charge_set.lines, label
      assert_empty charge_set.diagnoses, label
      assert_equal [ [ :encounter_diagnosis_unreadable, "Encounter/enc-r7a" ], [ :no_diagnosis, "Procedure/p1" ] ],
                   problem_tuples(charge_set), label
    end
  end

  # B: two or more unranked entries are ambiguous even beside a ranked one.

  def test_r7_b_two_unranked_entries_beside_a_ranked_one_impose_no_claim_order
    enc = Factory.encounter(
      id: "enc-r7b",
      diagnosis: [ Factory.encounter_diagnosis_ref("b"), Factory.encounter_diagnosis_ref("c"),
                   Factory.encounter_diagnosis_ref("a", rank: 1) ]
    )
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, reasons: %w[c b]) ],
                       conditions: conditions_a_and_b + [ Factory.condition(id: "c", icd10: "F43.10") ])

    assert_diagnoses_exact(charge_set, [ [ 1, "F43.10" ], [ 2, "F41.1" ] ])
    assert_equal [ [ 1, 2 ] ], pointer_lists(charge_set)
    assert_problems_exact(charge_set, [ [ :diagnosis_rank_ambiguous, "Encounter/enc-r7b" ] ])
  end

  # C: a location status must be a FHIR EncounterLocationStatus code.

  def unknown_location_statuses
    [ "Active", "", "bogus", "in-progress" ]
  end

  def test_r7_c_unknown_location_status_with_amb_is_unknown
    unknown_location_statuses.each do |status|
      enc = Factory.encounter(class_code: "AMB",
                              locations: [ Factory.location_entry(physical("ho"), status: status) ])

      assert_modality_unknown(build_visit(enc), "AMB with location status #{status.inspect}")
    end
  end

  def test_r7_c_unknown_location_status_beside_an_active_location_with_vr_is_unknown
    unknown_location_statuses.each do |status|
      enc = Factory.encounter(
        class_code: "VR", video_type: true,
        locations: [ Factory.location_entry(physical("ho"), status: status, id: "loc-synth-home"),
                     Factory.location_entry(physical("bu"), status: "active", id: "loc-synth-bu") ]
      )

      assert_modality_unknown(build_visit(enc), "VR video with location status #{status.inspect}")
    end
  end

  def test_r7_c_reserved_location_is_ignored_like_a_planned_one
    enc = Factory.encounter(
      class_code: "VR", video_type: true,
      locations: [ Factory.location_entry(physical("ho"), status: "reserved", id: "loc-synth-home"),
                   Factory.location_entry(physical("bu"), status: "active", id: "loc-synth-bu") ]
    )

    assert_single_line(build_visit(enc), modality: :telehealth_other, place_of_service: "02", modifiers: [ "95" ])
  end

  # D: Procedure.code follows the one coded-lookup rule, so a bare
  # {system, code} on the concept is one coding.

  def build_with_procedure_code(code)
    enc = Factory.encounter
    build(encounter: enc, procedures: [ visit_procedure(enc).merge("code" => code) ], conditions: [ f411 ])
  end

  def test_r7_d_bare_cpt_code_beside_a_different_cpt_coding_is_ambiguous
    code = Factory.bare_procedure_code("90834", codings: [ Factory.coding(Factory::CPT, "90837") ])
    charge_set = build_with_procedure_code(code)

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [ [ :procedure_code_ambiguous, "Procedure/p1" ] ])
  end

  def test_r7_d_bare_cpt_code_alone_bills
    charge_set = build_with_procedure_code(Factory.bare_procedure_code("90837"))

    assert_equal [ "90837" ], charge_set.lines.map(&:procedure_code)
    assert_empty charge_set.problems
  end

  # E: a stated reasonCode is not silence, so it never falls back to the
  # encounter's principal diagnosis.

  def test_r7_e_reason_code_without_a_reason_reference_is_unresolved_and_never_falls_back
    enc = Factory.encounter(diagnosis: [ Factory.encounter_diagnosis_ref("c1", rank: 1) ])
    proc = visit_procedure(enc, reasons: []).merge("reasonCode" => [ Factory.reason_code("F33.1") ])
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ f411 ],
                       price_list: refute_price_list_called)

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [ [ :diagnosis_unresolved, "Procedure/p1" ] ])
  end

  def test_r7_e_reason_reference_beside_a_reason_code_still_governs
    enc = Factory.encounter
    proc = visit_procedure(enc).merge("reasonCode" => [ Factory.reason_code("F33.1") ])
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ f411 ])

    assert_equal 1, charge_set.lines.length
    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ] ])
    assert_empty charge_set.problems
  end

  # F: low items.

  def ids_outside_the_fhir_grammar
    [ "free text 1980-01-01", "enc_synth_1", "e" * 65 ]
  end

  def test_r7_f_encounter_id_outside_the_fhir_id_grammar_gives_no_encounter_reference
    ids_outside_the_fhir_grammar.each do |id|
      enc = Factory.encounter(id: id, status: "in-progress")
      charge_set = build(encounter: enc, price_list: refute_price_list_called)

      assert_nil charge_set.encounter_reference, id
      assert_empty charge_set.lines, id
      refute_includes charge_set.inspect, id
    end
  end

  def test_r7_f_finished_encounter_with_an_unreadable_id_is_encounter_malformed
    ids_outside_the_fhir_grammar.each do |id|
      charge_set = build_visit(Factory.encounter(id: id), price_list: refute_price_list_called)

      assert_nil charge_set.encounter_reference, id
      assert_empty charge_set.lines, id
      assert_empty charge_set.diagnoses, id
      assert_equal [ [ :encounter_malformed, nil ] ], problem_tuples(charge_set), id
      refute_includes charge_set.inspect, id
    end
  end

  def test_r7_f_procedure_id_outside_the_fhir_id_grammar_is_procedure_missing_id
    enc = Factory.encounter
    [ "p 1", "p_1", "p" * 65 ].each do |id|
      charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, id: id) ], conditions: [ f411 ],
                         price_list: refute_price_list_called)

      assert_empty charge_set.lines, id
      assert_empty charge_set.diagnoses, id
      assert_equal [ [ :procedure_missing_id, nil ] ], problem_tuples(charge_set), id
      refute_includes charge_set.inspect, id
    end
  end

  def test_r7_f_free_text_reason_reference_is_unresolved_on_the_procedure_and_never_echoed
    enc = Factory.encounter
    charge_set = build(encounter: enc,
                       procedures: [ visit_procedure(enc, reasons: [ "pt reports anxiety" ]) ],
                       conditions: [ f411 ])

    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [ [ :diagnosis_unresolved, "Procedure/p1" ] ])
    refute_includes charge_set.inspect, "pt reports anxiety"
  end

  def test_r7_f_payer_identifier_that_is_not_an_identifier_is_coverage_payer_missing
    [ "Subscriber Jordan Example", "PAYER_SYNTH_01", "P" * 81 ].each do |value|
      charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(payer_identifier: value))

      assert_equal 1, charge_set.lines.length, value
      assert_nil charge_set.coverage.payer_identifier, value
      assert_equal [ [ :coverage_payer_missing, "Coverage/cov-synth-1" ] ], problem_tuples(charge_set), value
      refute_includes charge_set.inspect, value
    end
  end

  def test_r7_f_well_formed_payer_identifier_still_copies
    charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(payer_identifier: "EXPAYER01"))

    assert_equal "EXPAYER01", charge_set.coverage.payer_identifier
    assert_empty charge_set.problems
  end

  def test_r7_f_logical_reference_performer_beside_a_practitioner_with_another_npi_is_unresolved
    logical = Factory.untyped_identifier_performer(npi: Factory::SECOND_RENDERING_NPI)

    assert_rendering_unresolved(build_performers([ logical, rendering_practitioner ]), "logical reference first")
    assert_rendering_unresolved(build_performers([ rendering_practitioner, logical ]), "logical reference last")
  end

  SYNTHETIC_ICD10 = %w[
    F32.0 F32.1 F32.9 F33.0 F33.1 F33.9 F40.10
    F41.0 F41.1 F41.9 F43.10 F43.20 F43.21
  ].freeze

  # Four billable procedures naming the first `count` synthetic diagnoses,
  # four to a line, each diagnosis once.
  def build_with_claim_diagnoses(count)
    enc = Factory.encounter
    ids = Array.new(count) { |index| "dx#{index + 1}" }
    conditions = ids.each_with_index.map { |id, index| Factory.condition(id: id, icd10: SYNTHETIC_ICD10.fetch(index)) }
    procedures = ids.each_slice(4).zip(%w[90837 90834 90846 90847]).each_with_index.map do |(reasons, code), index|
      visit_procedure(enc, id: "p#{index + 1}", code: code, reasons: reasons)
    end
    build(encounter: enc, procedures: procedures, conditions: conditions)
  end

  def test_r7_f_more_than_twelve_claim_diagnoses_is_too_many_claim_diagnoses
    charge_set = build_with_claim_diagnoses(13)

    assert_problems_exact(charge_set, [ [ :too_many_claim_diagnoses, nil ] ])
    assert_operator charge_set.diagnoses.length, :<=, 12
  end

  def test_r7_f_twelve_claim_diagnoses_fit_on_the_claim
    charge_set = build_with_claim_diagnoses(12)

    assert_equal 3, charge_set.lines.length
    assert_equal SYNTHETIC_ICD10.first(12), charge_set.diagnoses.map(&:code)
    assert_empty charge_set.problems
  end

  # -- ADR 0003 ---------------------------------------------------------------

  def test_charge_set_inspect_emits_no_free_text_phi_from_fixtures
    enc = Factory.encounter
    cond = Factory.condition(id: "c1", icd10: "F41.1", note: Factory::PHI_TRAP_NOTE)
    proc = Factory.procedure(id: "p1", encounter_id: enc.fetch("id"), code: "90834",
                             note: Factory::PHI_TRAP_NOTE, reason_condition_ids: [ "c1" ])
    charge_set = build(encounter: enc, procedures: [ proc ], conditions: [ cond ])
    rendered = charge_set.inspect

    refute_includes rendered, Factory::PHI_TRAP_NOTE
    refute_match(/SYNTH-SUB-GIVEN/, rendered)
    refute_match(/SYNTH-SUB-FAMILY/, rendered)
  end

  # -- round 8 (continue): payors, principal, coverage status --
  #
  # Absence of data is never verification. Synthetic fixtures only.

  # A: more than one Coverage.payor is ambiguous. The first never wins.

  def organization_payor(id, identifier)
    { "reference" => "Organization/#{id}", "identifier" => { "value" => identifier } }
  end

  # The line still bills; the coverage names no payer and copies no identifier.
  def assert_payer_ambiguous(charge_set, coverage_id, identifiers)
    assert_equal 1, charge_set.lines.length, charge_set.problems.inspect
    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ] ])
    refute_nil charge_set.coverage
    assert_nil charge_set.coverage.payer_identifier
    assert_problems_exact(charge_set, [ [ :coverage_payer_ambiguous, "Coverage/#{coverage_id}" ] ])
    identifiers.each { |identifier| refute_includes charge_set.inspect, identifier }
  end

  def test_r8_a_two_organization_payors_with_different_identifiers_are_ambiguous
    payors = [ organization_payor("org-payer-synth-2", "PAYER-SYNTH-02"),
               organization_payor("org-payer-synth-3", "PAYER-SYNTH-03") ]
    charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(id: "cov-r8a", payor: payors))

    assert_payer_ambiguous(charge_set, "cov-r8a", %w[PAYER-SYNTH-02 PAYER-SYNTH-03])
  end

  def test_r8_a_two_organization_payors_with_the_same_identifier_are_ambiguous
    payors = [ organization_payor("org-payer-synth-2", "PAYER-SYNTH-02"),
               organization_payor("org-payer-synth-3", "PAYER-SYNTH-02") ]
    charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(id: "cov-r8a", payor: payors))

    assert_payer_ambiguous(charge_set, "cov-r8a", %w[PAYER-SYNTH-02])
  end

  def test_r8_a_organization_payor_followed_by_a_patient_payor_is_ambiguous
    payors = [ organization_payor("org-payer-synth-2", "PAYER-SYNTH-02"),
               { "reference" => "Patient/pat-synth-selfpay", "identifier" => { "value" => "MRN-SYNTH-R8A" } } ]
    charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(id: "cov-r8a", payor: payors))

    assert_payer_ambiguous(charge_set, "cov-r8a", %w[PAYER-SYNTH-02 MRN-SYNTH-R8A])
    refute_problems_include(charge_set, :coverage_payer_not_organization)
  end

  def test_r8_a_patient_payor_followed_by_an_organization_payor_is_ambiguous
    payors = [ { "reference" => "Patient/pat-synth-selfpay", "identifier" => { "value" => "MRN-SYNTH-R8A" } },
               organization_payor("org-payer-synth-2", "PAYER-SYNTH-02") ]
    charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(id: "cov-r8a", payor: payors))

    assert_payer_ambiguous(charge_set, "cov-r8a", %w[PAYER-SYNTH-02 MRN-SYNTH-R8A])
    refute_problems_include(charge_set, :coverage_payer_not_organization)
  end

  # B: no stated rank 1 means no principal. Another rank is never promoted.
  # build_fallback_visit: c1 is F41.1 and c2 is F32.1, encounter enc-synth-1.

  def assert_no_principal_blocks_the_fallback(charge_set)
    assert_empty charge_set.lines
    assert_empty charge_set.diagnoses
    assert_problems_exact(charge_set, [
      [ :diagnosis_principal_missing, "Encounter/enc-synth-1" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])
  end

  def test_r8_b_unranked_entry_beside_rank_2_states_no_principal
    charge_set = build_fallback_visit(
      [ Factory.encounter_diagnosis_ref("c1"), Factory.encounter_diagnosis_ref("c2", rank: 2) ]
    )

    assert_no_principal_blocks_the_fallback(charge_set)
  end

  def test_r8_b_ranks_2_and_3_state_no_principal
    charge_set = build_fallback_visit(
      [ Factory.encounter_diagnosis_ref("c1", rank: 2), Factory.encounter_diagnosis_ref("c2", rank: 3) ]
    )

    assert_no_principal_blocks_the_fallback(charge_set)
  end

  # build_cross_reasoned_visit: p1 names c2 (F41.1), then p2 names c1 (F32.1).
  def test_r8_b_list_without_a_principal_imposes_no_claim_order_on_reasoned_lines
    charge_set = build_cross_reasoned_visit(
      [ Factory.encounter_diagnosis_ref("c1", rank: 2), Factory.encounter_diagnosis_ref("c2", rank: 3) ]
    )

    assert_equal 2, charge_set.lines.length
    assert_first_use_order(charge_set, "ranks 2 and 3")
    assert_problems_exact(charge_set, [ [ :diagnosis_principal_missing, "Encounter/enc-r6f" ] ])
  end

  def test_r8_b_rank_1_with_a_gap_still_bills_the_fallback
    charge_set = build_fallback_visit(
      [ Factory.encounter_diagnosis_ref("c1", rank: 1), Factory.encounter_diagnosis_ref("c2", rank: 3) ]
    )

    assert_empty charge_set.problems
    assert_diagnoses_exact(charge_set, [ [ 1, "F41.1" ] ])
    assert_equal [ [ 1 ] ], pointer_lists(charge_set)
  end

  def test_r8_b_rank_1_after_one_unranked_entry_still_bills_the_fallback
    charge_set = build_fallback_visit(
      [ Factory.encounter_diagnosis_ref("c1"), Factory.encounter_diagnosis_ref("c2", rank: 1) ]
    )

    assert_empty charge_set.problems
    assert_diagnoses_exact(charge_set, [ [ 1, "F32.1" ] ])
    assert_equal [ [ 1 ] ], pointer_lists(charge_set)
  end

  def test_r8_b_another_list_problem_is_not_also_principal_missing
    ambiguous = build_fallback_visit(
      [ Factory.encounter_diagnosis_ref("c1"), Factory.encounter_diagnosis_ref("c2") ]
    )
    assert_empty ambiguous.lines
    assert_problems_exact(ambiguous, [
      [ :diagnosis_rank_ambiguous, "Encounter/enc-synth-1" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])

    invalid = build_fallback_visit([ Factory.encounter_diagnosis_ref("c1", rank: "1") ])
    assert_empty invalid.lines
    assert_problems_exact(invalid, [
      [ :diagnosis_rank_invalid, "Condition/c1" ],
      [ :no_diagnosis, "Procedure/p1" ]
    ])
  end

  # C: Coverage.status is a FHIR R4 fm-status code, and only active coverage
  # is used. A status in the wrong shape (not a String, or empty) stays
  # :coverage_malformed; the shape tests pin that. Each coverage below also carries a Patient payor and an invalid
  # audio-only modifier: a coverage that is not used reports neither.

  R8_NO_STATUS_KEY = Object.new.freeze

  def unused_coverage(status)
    coverage = Factory.coverage(
      id: "cov-r8c",
      payor: [ { "reference" => "Patient/pat-synth-selfpay", "identifier" => { "value" => "MRN-SYNTH-R8C" } } ],
      audio_only_modifier: "bad!"
    )
    status.equal?(R8_NO_STATUS_KEY) ? coverage.except("status") : coverage.merge("status" => status)
  end

  # Lines build as they would with no coverage: in person, and audio-only
  # with the default modifier 93.
  def assert_coverage_not_used(status, code, label)
    in_person = build_visit(Factory.encounter, coverage: unused_coverage(status))
    audio = build_visit(Factory.encounter(class_code: "VR", at_home: true, audio_only_type: true),
                        coverage: unused_coverage(status))

    [ in_person, audio ].each do |charge_set|
      assert_nil charge_set.coverage, label
      assert_equal [ [ code, "Coverage/cov-r8c" ] ], problem_tuples(charge_set), label
      assert_equal 1, charge_set.lines.length, label
      assert_equal [ [ 1, "F41.1" ] ], diagnosis_tuples(charge_set), label
      refute_includes charge_set.inspect, "MRN-SYNTH-R8C", label
      refute_includes charge_set.inspect, "bad!", label
    end
    assert_equal :in_person, in_person.lines.first.encounter_modality, label
    assert_equal :audio_only, audio.lines.first.encounter_modality, label
    assert_equal [ "93" ], audio.lines.first.modifiers, label
    [ in_person, audio ]
  end

  def test_r8_c_active_coverage_is_built_as_today
    charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(id: "cov-r8c", status: "active"))

    assert_equal 1, charge_set.lines.length
    assert_empty charge_set.problems
    assert_equal "active", charge_set.coverage.status
    assert_equal "Coverage/cov-r8c", charge_set.coverage.identifier
    assert_equal "PAYER-SYNTH-01", charge_set.coverage.payer_identifier
  end

  def test_r8_c_coverage_without_a_status_is_coverage_status_missing
    { "no status key" => R8_NO_STATUS_KEY, "a nil status" => nil }.each do |label, status|
      assert_coverage_not_used(status, :coverage_status_missing, label)
    end
  end

  def test_r8_c_coverage_that_is_not_active_is_not_used
    %w[cancelled draft entered-in-error].each do |status|
      assert_coverage_not_used(status, :coverage_not_active, status)
    end
  end

  def test_r8_c_coverage_status_outside_the_fhir_codes_is_coverage_status_invalid
    {
      "capitalised" => "Active",
      "a leading space" => " active",
      "inactive" => "inactive",
      "suspended" => "suspended",
      "free text" => "SYNTH-FREE-TEXT-NOTE"
    }.each do |label, status|
      charge_sets = assert_coverage_not_used(status, :coverage_status_invalid, label)
      charge_sets.each { |charge_set| refute_includes charge_set.inspect, status, label }
    end
  end
end
