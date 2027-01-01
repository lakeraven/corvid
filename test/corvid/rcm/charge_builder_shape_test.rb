# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "corvid/rcm/charge_builder"
require_relative "fhir_encounter_factory"

# Present in the wrong shape is never absent, at every level the builder
# reads. These pin the places the round-6 sweep made fail closed beyond the
# brief's items A–G. Synthetic fixtures only.
class Corvid::Rcm::ChargeBuilderShapeTest < Minitest::Test
  Factory = Corvid::Rcm::FhirEncounterFactory
  Builder = Corvid::Rcm::ChargeBuilder

  def build(encounter:, procedures: [], conditions: [ f411 ], coverage: Factory.coverage,
            price_list: Factory.flat_price)
    Builder.build(encounter: encounter, procedures: procedures, conditions: conditions,
                  coverage: coverage, price_list: price_list)
  end

  def f411
    Factory.condition(id: "c1", icd10: "F41.1")
  end

  def visit_procedure(enc, id: "p1", code: "90837", reasons: [ "c1" ], **options)
    Factory.procedure(id: id, encounter_id: enc.fetch("id"), code: code,
                      reason_condition_ids: reasons, **options)
  end

  def build_visit(enc, **options)
    build(encounter: enc, procedures: [ visit_procedure(enc) ], **options)
  end

  def problem_tuples(charge_set)
    charge_set.problems.map { |p| [ p.code, p.reference ] }
  end

  def npi_identifier(value)
    { "system" => Factory::NPI, "value" => value }
  end

  def build_performers(performers)
    enc = Factory.encounter
    build(encounter: enc, procedures: [ visit_procedure(enc, performers: performers) ])
  end

  def rendering_practitioner
    Factory.practitioner_performer_with_identifiers(
      reference: "Practitioner/a", identifiers: [ npi_identifier(Factory::RENDERING_NPI) ]
    )
  end

  def assert_rendering_unresolved(charge_set, label)
    assert_equal 1, charge_set.lines.length, label
    assert_nil charge_set.rendering_provider_npi, label
    assert_equal [ [ :rendering_provider_missing, "Procedure/p1" ] ], problem_tuples(charge_set), label
  end

  def assert_no_line(charge_set, expected, label)
    assert_empty charge_set.lines, label
    assert_empty charge_set.diagnoses, label
    assert_equal expected, problem_tuples(charge_set), label
  end

  # Top-level inputs.

  def test_encounter_that_is_not_a_hash_is_encounter_malformed
    enc = Factory.encounter
    { "nil" => nil, "an Array wrapping an Encounter" => [ enc ], "a String" => "Encounter/enc-synth-1" }
      .each do |label, encounter|
        charge_set = build(encounter: encounter, procedures: [ visit_procedure(enc) ],
                           price_list: ->(_code, _modifiers) { flunk("price_list must not be called") })

        assert_no_line(charge_set, [ [ :encounter_malformed, nil ] ], "encounter as #{label}")
        assert_nil charge_set.encounter_reference
      end
  end

  def test_coverage_with_an_id_or_status_in_the_wrong_shape_is_coverage_malformed
    {
      "an Integer status" => Factory.coverage(status: 1),
      "an empty status" => Factory.coverage(status: ""),
      "an Array status" => Factory.coverage(status: [ "active" ]),
      "a Hash status" => Factory.coverage(status: { "code" => "active" }),
      "an Array id" => Factory.coverage(id: [ "cov-synth-1" ]),
      "an empty id" => Factory.coverage(id: "")
    }.each do |label, coverage|
      charge_set = build_visit(Factory.encounter, coverage: coverage)

      assert_no_line(charge_set, [ [ :coverage_malformed, nil ] ], "coverage with #{label}")
      assert_nil charge_set.coverage
      refute_includes charge_set.inspect, "MEMBER-SYNTH-999"
    end
  end

  # Amended in round 8 (continue): a coverage with no status is not used.
  # The line still builds. Was test_coverage_without_a_status_still_builds.
  def test_coverage_without_a_status_is_coverage_status_missing
    coverage = Factory.coverage.except("status")
    charge_set = build_visit(Factory.encounter, coverage: coverage)

    assert_equal 1, charge_set.lines.length
    assert_nil charge_set.coverage
    assert_equal [ [ :coverage_status_missing, "Coverage/cov-synth-1" ] ], problem_tuples(charge_set)
  end

  # Coded lookups: a system that is not a String cannot be ruled out.

  def test_non_string_coding_system_makes_the_encounter_type_ambiguous
    concept = Factory.type_concept(Factory.coding(42, Factory::VIDEOCONF))
    enc = Factory.encounter(class_code: "AMB", type_concepts: [ concept ])

    assert_no_line(build_visit(enc), [ [ :encounter_modality_unknown, nil ] ], "AMB")
  end

  def test_non_string_coding_system_beside_an_icd10_code_is_not_billable
    codings = [ Factory.coding(Factory::ICD10, "F41.1"), Factory.coding([ Factory::ICD10 ], "F32.1") ]
    enc = Factory.encounter
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc) ],
                       conditions: [ Factory.condition(id: "c1", code_codings: codings) ])

    assert_no_line(charge_set, [ [ :diagnosis_not_billable, "Condition/c1" ], [ :no_diagnosis, "Procedure/p1" ] ],
                   "Array system")
  end

  def test_condition_code_that_is_not_a_hash_is_not_billable
    enc = Factory.encounter
    condition = f411.merge("code" => [ { "coding" => [ Factory.coding(Factory::ICD10, "F41.1") ] } ])
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc) ], conditions: [ condition ])

    assert_no_line(charge_set, [ [ :diagnosis_not_billable, "Condition/c1" ], [ :no_diagnosis, "Procedure/p1" ] ],
                   "code as an Array")
  end

  def test_procedure_code_in_the_wrong_shape_is_procedure_code_ambiguous
    enc = Factory.encounter
    {
      "a non-String system beside CPT" => visit_procedure(
        enc, code_codings: [ Factory.coding(Factory::CPT, "90837"), Factory.coding(7, "90834") ]
      ),
      "a String coding element" => visit_procedure(enc, code_codings: [ "90837" ]),
      "code as a String" => visit_procedure(enc).merge("code" => "90837")
    }.each do |label, procedure|
      charge_set = build(encounter: enc, procedures: [ procedure ])

      assert_no_line(charge_set, [ [ :procedure_code_ambiguous, "Procedure/p1" ] ], label)
    end
  end

  # Rendering provider identifiers.

  def test_blank_or_missing_npi_value_beside_a_valid_npi_is_unresolved
    [ "", nil, 1_999_999_992 ].each do |value|
      performer = Factory.practitioner_performer_with_identifiers(
        reference: "Practitioner/a",
        identifiers: [ npi_identifier(Factory::RENDERING_NPI), npi_identifier(value) ]
      )

      assert_rendering_unresolved(build_performers([ performer ]), "NPI value #{value.inspect}")
    end
  end

  def test_identifier_element_in_the_wrong_shape_beside_a_valid_npi_is_unresolved
    {
      "a String identifier element" => [ npi_identifier(Factory::RENDERING_NPI), Factory::SECOND_RENDERING_NPI ],
      "a non-String system" => [ npi_identifier(Factory::RENDERING_NPI), { "system" => 9, "value" => "x" } ]
    }.each do |label, identifiers|
      performer = Factory.practitioner_performer_with_identifiers(reference: "Practitioner/a",
                                                                  identifiers: identifiers)

      assert_rendering_unresolved(build_performers([ performer ]), label)
    end
  end

  def test_performer_without_an_actor_beside_a_practitioner_is_unresolved
    [ {}, { "actor" => nil } ].each do |performer|
      assert_rendering_unresolved(build_performers([ performer, rendering_practitioner ]), performer.inspect)
    end
  end

  def test_performer_with_a_non_string_type_and_no_reference_is_unresolved
    performer = { "actor" => { "type" => [ "Practitioner" ],
                               "identifier" => [ npi_identifier(Factory::SECOND_RENDERING_NPI) ] } }

    assert_rendering_unresolved(build_performers([ performer, rendering_practitioner ]), "Array type")
  end

  def test_versioned_practitioner_reference_is_unresolved
    performer = Factory.practitioner_performer_with_identifiers(
      reference: "Practitioner/a/_history/2", identifiers: [ npi_identifier(Factory::RENDERING_NPI) ]
    )

    assert_rendering_unresolved(build_performers([ performer ]), "versioned reference")
  end

  # Diagnoses.

  def test_reason_reference_element_that_is_not_a_hash_is_diagnosis_unresolved
    enc = Factory.encounter
    procedure = visit_procedure(enc).merge("reasonReference" => [ { "reference" => "Condition/c1" }, "Condition/c1" ])
    charge_set = build(encounter: enc, procedures: [ procedure ])

    assert_no_line(charge_set, [ [ :diagnosis_unresolved, "Procedure/p1" ] ], "String reasonReference element")
  end

  def test_bare_refuted_verification_beside_a_confirmed_coding_is_not_billable
    enc = Factory.encounter
    condition = f411.merge(
      "verificationStatus" => {
        "system" => Factory::CONDITION_VERIFICATION, "code" => "refuted",
        "coding" => [ Factory.coding(Factory::CONDITION_VERIFICATION, "confirmed") ]
      }
    )
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc) ], conditions: [ condition ])

    assert_no_line(charge_set, [ [ :diagnosis_not_billable, "Condition/c1" ], [ :no_diagnosis, "Procedure/p1" ] ],
                   "bare refuted")
  end

  def test_verification_coding_element_that_is_not_a_hash_is_not_billable
    enc = Factory.encounter
    condition = Factory.condition(
      id: "c1", icd10: "F41.1",
      verification_codings: [ Factory.coding(Factory::CONDITION_VERIFICATION, "confirmed"), "confirmed" ]
    )
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc) ], conditions: [ condition ])

    assert_no_line(charge_set, [ [ :diagnosis_not_billable, "Condition/c1" ], [ :no_diagnosis, "Procedure/p1" ] ],
                   "String verification coding")
  end

  # performed[x] and dateTimes.

  def test_performed_date_time_beside_another_performed_choice_is_serviced_date_missing
    enc = Factory.encounter
    procedure = visit_procedure(enc).merge("performedString" => "SYNTH afternoon")
    charge_set = build(encounter: enc, procedures: [ procedure ])

    assert_no_line(charge_set, [ [ :serviced_date_missing, "Procedure/p1" ] ], "performedString")
  end

  def test_impossible_performed_date_time_is_serviced_date_missing
    enc = Factory.encounter
    [ "2026-08-15T13:59:60-07:00", "2026-08-15T13:60:00-07:00", "2026-02-30T14:00:00-07:00" ].each do |value|
      procedure = visit_procedure(enc, performed_at: nil, performed_date_time: value)
      charge_set = build(encounter: enc, procedures: [ procedure ])

      assert_no_line(charge_set, [ [ :serviced_date_missing, "Procedure/p1" ] ], value)
    end
  end

  # Coverage extensions.

  def test_extension_element_that_is_not_a_hash_is_an_invalid_audio_only_modifier
    enc = Factory.encounter(class_code: "VR", at_home: true, audio_only_type: true)
    coverage = Factory.coverage(audio_only_modifier: "FQ")
    coverage["extension"] += [ "FQ" ]
    charge_set = build_visit(enc, coverage: coverage)

    assert_no_line(charge_set, [ [ :audio_only_modifier_invalid, "Coverage/cov-synth-1" ] ], "String extension")
  end

  def test_payor_with_a_versioned_organization_reference_is_not_an_organization
    coverage = Factory.coverage(payor: [ { "reference" => "Organization/org-payer-synth-1/_history/3",
                                           "identifier" => { "value" => "PAYER-SYNTH-01" } } ])
    charge_set = build_visit(Factory.encounter, coverage: coverage)

    assert_equal 1, charge_set.lines.length
    assert_nil charge_set.coverage.payer_identifier
    assert_equal [ [ :coverage_payer_not_organization, "Coverage/cov-synth-1" ] ], problem_tuples(charge_set)
  end

  # Round-4 sweep: each place that read a present value as absent, or
  # skipped it, now fails closed with a named problem.

  def refute_price_list_called
    ->(_code, _modifiers) { flunk("price_list must not be called") }
  end

  def test_encounter_status_in_the_wrong_shape_is_encounter_malformed
    { "an Integer" => 5, "an empty String" => "", "an Array" => [ "finished" ] }.each do |label, status|
      enc = Factory.encounter.merge("status" => status)
      charge_set = build_visit(enc, price_list: refute_price_list_called)

      assert_no_line(charge_set, [ [ :encounter_malformed, nil ] ], "encounter status as #{label}")
    end
  end

  def test_coverage_id_outside_the_fhir_id_grammar_is_coverage_malformed
    [ "cov synth 1", "cov_synth_1", "c" * 65 ].each do |id|
      charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(id: id),
                                                  price_list: refute_price_list_called)

      assert_no_line(charge_set, [ [ :coverage_malformed, nil ] ], id)
      refute_includes charge_set.inspect, id
    end
  end

  def test_unreadable_or_logical_reason_reference_is_unresolved_on_the_procedure
    enc = Factory.encounter(diagnosis: [ Factory.encounter_diagnosis_ref("c1", rank: 1) ])
    {
      "an absolute URL" => { "reference" => "https://ehr.example/fhir/Condition/c1" },
      "a versioned reference" => { "reference" => "Condition/c1/_history/2" },
      "a display alone" => { "display" => "SYNTH reason" },
      "an identifier alone" => { "identifier" => { "value" => "SYNTH-DX-1" } }
    }.each do |label, element|
      procedure = visit_procedure(enc).merge("reasonReference" => [ { "reference" => "Condition/c1" }, element ])
      charge_set = build(encounter: enc, procedures: [ procedure ], price_list: refute_price_list_called)

      assert_no_line(charge_set, [ [ :diagnosis_unresolved, "Procedure/p1" ] ], label)
      refute_includes charge_set.inspect, "SYNTH reason"
    end
  end

  def test_reason_code_in_the_wrong_shape_without_a_reason_reference_is_unresolved
    enc = Factory.encounter(diagnosis: [ Factory.encounter_diagnosis_ref("c1", rank: 1) ])
    { "a Hash" => Factory.reason_code("F41.1"), "a String element" => [ "F41.1" ] }.each do |label, reason_code|
      procedure = visit_procedure(enc, reasons: []).merge("reasonCode" => reason_code)
      charge_set = build(encounter: enc, procedures: [ procedure ], price_list: refute_price_list_called)

      assert_no_line(charge_set, [ [ :diagnosis_unresolved, "Procedure/p1" ] ], "reasonCode as #{label}")
    end
  end

  def test_empty_reason_code_is_no_stated_reason_and_falls_back
    enc = Factory.encounter(diagnosis: [ Factory.encounter_diagnosis_ref("c1", rank: 1) ])
    procedure = visit_procedure(enc, reasons: []).merge("reasonCode" => [])
    charge_set = build(encounter: enc, procedures: [ procedure ])

    assert_equal 1, charge_set.lines.length
    assert_empty charge_set.problems
  end

  def test_encounter_diagnosis_that_is_not_an_array_is_named_unreadable
    enc = Factory.encounter(id: "enc-r4s").merge("diagnosis" => Factory.encounter_diagnosis_ref("c1", rank: 1))
    charge_set = build(encounter: enc, procedures: [ visit_procedure(enc, reasons: []) ])

    assert_no_line(charge_set, [ [ :encounter_diagnosis_unreadable, "Encounter/enc-r4s" ],
                                 [ :no_diagnosis, "Procedure/p1" ] ], "diagnosis as a Hash")
  end

  def test_organization_payor_without_one_readable_identifier_is_coverage_payer_missing
    org = "Organization/org-payer-synth-1"
    {
      "no identifier" => { "reference" => org },
      "an identifier with no value" => { "reference" => org, "identifier" => { "system" => "urn:synth" } },
      "a non-String value" => { "reference" => org, "identifier" => { "value" => 12_345 } },
      "two distinct values" => { "reference" => org,
                                 "identifier" => [ { "value" => "PAYER-SYNTH-01" }, { "value" => "PAYER-SYNTH-02" } ] },
      "a String identifier element" => { "reference" => org, "identifier" => [ "PAYER-SYNTH-01" ] }
    }.each do |label, payor|
      charge_set = build_visit(Factory.encounter, coverage: Factory.coverage(payor: [ payor ]))

      assert_equal 1, charge_set.lines.length, label
      assert_nil charge_set.coverage.payer_identifier, label
      assert_equal [ [ :coverage_payer_missing, "Coverage/cov-synth-1" ] ], problem_tuples(charge_set), label
    end
  end

  def test_actor_with_no_reference_and_no_type_beside_a_practitioner_is_unresolved
    {
      "a display alone" => { "actor" => { "display" => "SYNTH clinician" } },
      "an empty actor" => { "actor" => {} }
    }.each do |label, performer|
      assert_rendering_unresolved(build_performers([ rendering_practitioner, performer ]), label)
    end
  end

  def test_condition_reference_id_outside_the_fhir_id_grammar_is_unresolved_on_the_procedure
    enc = Factory.encounter
    condition = Factory.condition(id: "c_1", icd10: "F41.1")
    procedure = visit_procedure(enc).merge("reasonReference" => [ { "reference" => "Condition/c_1" } ])
    charge_set = build(encounter: enc, procedures: [ procedure ], conditions: [ condition ],
                       price_list: refute_price_list_called)

    assert_no_line(charge_set, [ [ :diagnosis_unresolved, "Procedure/p1" ] ], "Condition/c_1")
  end
end
