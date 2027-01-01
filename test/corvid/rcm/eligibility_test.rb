# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "date"
require "open3"
require "rbconfig"
require "corvid"
require "corvid/rcm"

# Value types for the real-time eligibility check (270/271) on the
# clearinghouse seam. All data here is synthetic.
class Corvid::Rcm::EligibilityTest < Minitest::Test
  FIXED_CLOCK = -> { Time.utc(2026, 9, 1, 12, 0, 0) }
  SERVICE_DATE = Date.new(2026, 6, 15)
  GEM_ROOT = File.expand_path("../../..", __dir__)

  def inquiry(**overrides)
    Corvid::Rcm::EligibilityInquiry.new(
      patient_identifier: "PT-TOKEN-SYN-0001",
      payer_identifier: "PAYER-SYN-COMM",
      service_date: SERVICE_DATE,
      **overrides
    )
  end

  def synthetic_plan_for_active(**overrides)
    defaults = {
      payer_identifier: "PAYER-SYN-RCM",
      plan_name: "SYN-PLAN-UNIQUE-7701",
      group_number: "GRP-SYN-7701",
      coverage_start: Date.new(2001, 3, 17),
      coverage_end: nil
    }
    Corvid::Rcm::EligibilityPlan.new(**defaults.merge(overrides))
  end

  def synthetic_aaa_error(code: "72", description: "SYN-AAA-DESC-UNIQUE-8802")
    Corvid::Rcm::EligibilityError.new(code: code, description: description, followup_action: "C")
  end

  def active_response(**overrides)
    plans = overrides.fetch(:plans) { [ synthetic_plan_for_active ] }
    errors = overrides.fetch(:errors) { [] }
    Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: plans, errors: errors,
                                         **overrides.except(:plans, :errors))
  end

  # -- EligibilityInquiry ----------------------------------------------------

  def test_an_inquiry_carries_its_fields
    built = inquiry(member_identifier: "MBR-ACTIVE-0001", service_type_codes: %w[30 98],
                    provider_npi: "NPI-SYN-0001")

    assert_equal "PT-TOKEN-SYN-0001", built.patient_identifier
    assert_equal "PAYER-SYN-COMM", built.payer_identifier
    assert_equal "MBR-ACTIVE-0001", built.member_identifier
    assert_equal SERVICE_DATE, built.service_date
    assert_equal %w[30 98], built.service_type_codes
    assert_equal "NPI-SYN-0001", built.provider_npi
  end

  def test_an_inquiry_defaults_member_service_types_and_provider
    built = inquiry

    assert_nil built.member_identifier
    assert_equal [ "30" ], built.service_type_codes
    assert_nil built.provider_npi
  end

  def test_an_inquiry_is_a_value
    assert_operator Corvid::Rcm::EligibilityInquiry, :<, Data
    assert_equal inquiry, inquiry
    assert_predicate inquiry, :frozen?
  end

  def test_an_inquiry_freezes_its_service_type_codes
    codes = %w[30 98]
    built = inquiry(service_type_codes: codes)

    assert_predicate built.service_type_codes, :frozen?
    assert_predicate inquiry.service_type_codes, :frozen?
    assert_raises(FrozenError) { built.service_type_codes << "1" }
  end

  def test_an_inquiry_requires_a_service_date_keyword
    assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityInquiry.new(patient_identifier: "PT-TOKEN-SYN-0001",
                                         payer_identifier: "PAYER-SYN-COMM")
    end
  end

  def test_an_inquiry_refuses_a_missing_patient_identifier
    [ nil, "", "   " ].each do |blank|
      assert_raises(ArgumentError, "patient_identifier #{blank.inspect}") do
        inquiry(patient_identifier: blank)
      end
    end
  end

  def test_an_inquiry_refuses_a_missing_payer_identifier
    [ nil, "", "   " ].each do |blank|
      assert_raises(ArgumentError, "payer_identifier #{blank.inspect}") do
        inquiry(payer_identifier: blank)
      end
    end
  end

  def test_a_refused_inquiry_does_not_leak_what_it_was_given
    patient = "PT-TOKEN-DISTINCT-7731"
    member = "MBR-DISTINCT-4409"
    payer = "PAYER-DISTINCT-5512"

    no_payer = assert_raises(ArgumentError) do
      inquiry(patient_identifier: patient, member_identifier: member, payer_identifier: nil)
    end
    refute_includes no_payer.message, patient
    refute_includes no_payer.message, member

    no_patient = assert_raises(ArgumentError) do
      inquiry(patient_identifier: " ", member_identifier: member, payer_identifier: payer)
    end
    refute_includes no_patient.message, payer
    refute_includes no_patient.message, member
  end

  # -- EligibilityBenefit ----------------------------------------------------

  def test_a_benefit_defaults_every_field_to_nil
    benefit = Corvid::Rcm::EligibilityBenefit.new

    assert_nil benefit.service_type_code
    assert_nil benefit.code
    assert_nil benefit.coverage_level
    assert_nil benefit.amount
    assert_nil benefit.percent
    assert_nil benefit.in_network
  end

  def test_a_benefit_to_h_has_exactly_the_documented_keys
    benefit = Corvid::Rcm::EligibilityBenefit.new(service_type_code: "30", code: "C", coverage_level: "IND",
                                                  amount: BigDecimal("500.00"), in_network: true)

    assert_equal %i[service_type_code code coverage_level amount percent in_network], benefit.to_h.keys
    assert_equal({ service_type_code: "30", code: "C", coverage_level: "IND",
                   amount: BigDecimal("500.00"), percent: nil, in_network: true }, benefit.to_h)
  end

  # -- EligibilityError ------------------------------------------------------

  def test_an_error_carries_the_aaa_fields
    error = Corvid::Rcm::EligibilityError.new(code: "72", description: "Invalid/Missing Subscriber/Insured ID",
                                              followup_action: "C")

    assert_equal "72", error.code
    assert_equal "Invalid/Missing Subscriber/Insured ID", error.description
    assert_equal "C", error.followup_action
    assert_equal({ code: "72", description: "Invalid/Missing Subscriber/Insured ID", followup_action: "C" },
                 error.to_h)
  end

  def test_an_error_defaults_description_and_followup_action
    error = Corvid::Rcm::EligibilityError.new(code: "42")

    assert_nil error.description
    assert_nil error.followup_action
  end

  def test_an_error_is_classified_by_the_aaa_retry_policy
    invalid_member = Corvid::Rcm::EligibilityError.new(code: "72").classification
    payer_down = Corvid::Rcm::EligibilityError.new(code: "42").classification
    unheard_of = Corvid::Rcm::EligibilityError.new(code: "ZZ").classification

    assert_kind_of Corvid::Rcm::AaaClassification, invalid_member
    assert_equal Corvid::Rcm::AaaRetryPolicy.new.classify("72"), invalid_member
    assert_predicate invalid_member, :correctable_input?
    assert_predicate payer_down, :retryable?
    assert_predicate unheard_of, :unmapped?
    refute_predicate unheard_of, :mapped?
  end

  # -- EligibilityPlan -------------------------------------------------------

  def test_a_plan_carries_its_fields
    benefit = Corvid::Rcm::EligibilityBenefit.new(service_type_code: "30", code: "1")
    plan = Corvid::Rcm::EligibilityPlan.new(
      payer_identifier: "PAYER-SYN-COMM", plan_name: "Synthetic Commercial PPO", group_number: "GRP-SYN-0001",
      coverage_start: Date.new(2026, 1, 1), coverage_end: Date.new(2026, 12, 31), benefits: [ benefit ]
    )

    assert_equal "PAYER-SYN-COMM", plan.payer_identifier
    assert_equal "Synthetic Commercial PPO", plan.plan_name
    assert_equal "GRP-SYN-0001", plan.group_number
    assert_equal Date.new(2026, 1, 1), plan.coverage_start
    assert_equal Date.new(2026, 12, 31), plan.coverage_end
    assert_equal [ benefit ], plan.benefits
    assert_predicate plan.benefits, :frozen?
  end

  def test_a_plan_defaults_to_no_benefits_stored_frozen
    plan = Corvid::Rcm::EligibilityPlan.new(
      payer_identifier: "PAYER-SYN-MCD", plan_name: "Synthetic State Medicaid", group_number: nil,
      coverage_start: Date.new(2026, 1, 1), coverage_end: nil
    )

    assert_equal [], plan.benefits
    assert_predicate plan.benefits, :frozen?
    assert_nil plan.coverage_end
  end

  def test_a_plan_stores_a_frozen_copy_of_its_payer_identifier
    payer = +"PAYER-SYN-FREEZE-COPY-7711"
    plan = synthetic_plan_for_active(payer_identifier: payer)
    response = active_response(plans: [ plan ])

    stored = response.plans.first.payer_identifier
    assert_equal "PAYER-SYN-FREEZE-COPY-7711", stored
    assert_predicate stored, :frozen?

    payer.replace("   ")
    assert_equal "PAYER-SYN-FREEZE-COPY-7711", response.plans.first.payer_identifier
    assert_predicate response.plans.first.payer_identifier, :frozen?
  end

  def test_a_plan_leaves_a_nil_payer_identifier_nil
    plan = synthetic_plan_for_active(payer_identifier: nil, coverage_start: Date.new(2001, 3, 17))

    assert_nil plan.payer_identifier
  end

  # -- EligibilityResponse ---------------------------------------------------

  def test_the_outcomes_are_exactly_three
    assert_equal %i[active inactive undetermined], Corvid::Rcm::ELIGIBILITY_OUTCOMES
  end

  def test_a_response_defaults_to_empty_frozen_collections
    response = Corvid::Rcm::EligibilityResponse.new(outcome: :undetermined)

    assert_equal [], response.plans
    assert_equal [], response.errors
    assert_predicate response.plans, :frozen?
    assert_predicate response.errors, :frozen?
    assert_nil response.as_of
    assert_nil response.raw_reference
  end

  def test_a_response_freezes_the_arrays_it_is_given
    plan = Corvid::Rcm::EligibilityPlan.new(
      payer_identifier: "PAYER-SYN-COMM", plan_name: nil, group_number: nil,
      coverage_start: Date.new(2026, 1, 1), coverage_end: nil
    )
    error = Corvid::Rcm::EligibilityError.new(code: "42")
    response = Corvid::Rcm::EligibilityResponse.new(outcome: :undetermined, plans: [ plan ], errors: [ error ],
                                                    as_of: FIXED_CLOCK.call, raw_reference: "fixture-271-syn")

    assert_equal [ plan ], response.plans
    assert_equal [ error ], response.errors
    assert_predicate response.plans, :frozen?
    assert_predicate response.errors, :frozen?
    assert_equal Time.utc(2026, 9, 1, 12, 0, 0), response.as_of
    assert_equal "fixture-271-syn", response.raw_reference
  end

  def test_active_with_one_plan_and_no_errors_builds
    plan = synthetic_plan_for_active
    response = Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [ plan ], errors: [])

    assert_predicate response, :active?
    assert_equal [ plan ], response.plans
    assert_empty response.errors
  end

  def test_active_with_no_plan_raises_argument_error_naming_plan
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [], errors: [])
    end
    assert_match(/plan/i, error.message)
  end

  def test_active_with_plan_and_aaa_error_raises_argument_error_naming_error
    plan = synthetic_plan_for_active
    aaa = synthetic_aaa_error
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [ plan ], errors: [ aaa ])
    end
    assert_match(/error/i, error.message)
    refute_includes error.message, "72"
    refute_includes error.message, "SYN-AAA-DESC-UNIQUE-8802"
    refute_includes error.message, plan.plan_name
    refute_includes error.message, plan.group_number
  end

  def test_active_with_no_plan_and_aaa_error_raises_argument_error
    aaa = synthetic_aaa_error
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [], errors: [ aaa ])
    end
    assert_kind_of ArgumentError, error
    assert(error.message.match?(/plan/i) || error.message.match?(/error/i),
           "expected message to name plan or error, got: #{error.message.inspect}")
    refute_includes error.message, "72"
    refute_includes error.message, "SYN-AAA-DESC-UNIQUE-8802"
  end

  def test_active_refuses_a_plans_entry_that_is_not_an_eligibility_plan
    [ nil, "SYN-NOT-A-PLAN", Object.new ].each do |invalid|
      error = assert_raises(ArgumentError, "plans entry #{invalid.inspect}") do
        Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [ invalid ], errors: [])
      end
      assert_match(/plan/i, error.message)
    end
  end

  def test_active_refuses_a_real_plan_beside_nil
    plan = synthetic_plan_for_active
    error = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [ plan, nil ], errors: [])
    end
    assert_match(/plan/i, error.message)
    refute_includes error.message, plan.plan_name
    refute_includes error.message, plan.group_number
  end

  def test_active_with_usable_plan_and_non_plan_entry_names_eligibility_plan_not_missing
    plan = synthetic_plan_for_active
    refusal = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [ plan, nil ], errors: [])
    end
    assert_match(/plan/i, refusal.message)
    assert_match(/EligibilityPlan/, refusal.message)
    refute_match(/missing/i, refusal.message)
    refute_includes refusal.message, plan.plan_name
    refute_includes refusal.message, plan.group_number
  end

  def test_active_refuses_without_a_plan_having_both_coverage_start_date_and_non_blank_payer
    evidence_date = Date.new(2001, 3, 17)
    distinct_payer = "PAYER-SYN-EVID-7702"
    all_nil = Corvid::Rcm::EligibilityPlan.new(
      payer_identifier: nil, plan_name: "SYN-PLAN-ALL-NIL-7703", group_number: nil,
      coverage_start: nil, coverage_end: nil
    )
    half_start_only = synthetic_plan_for_active(
      payer_identifier: nil, coverage_start: evidence_date, plan_name: "SYN-HALF-START-7704"
    )
    half_payer_only = synthetic_plan_for_active(
      coverage_start: nil, payer_identifier: distinct_payer, plan_name: "SYN-HALF-PAYER-7705"
    )
    plan_sets = [
      [ all_nil ],
      [ synthetic_plan_for_active(coverage_start: nil) ],
      [ synthetic_plan_for_active(coverage_start: "") ],
      [ synthetic_plan_for_active(payer_identifier: nil, coverage_start: evidence_date) ],
      [ synthetic_plan_for_active(payer_identifier: "", coverage_start: evidence_date) ],
      [ synthetic_plan_for_active(payer_identifier: "   ", coverage_start: evidence_date) ],
      [ half_start_only, half_payer_only ]
    ]

    plan_sets.each do |plans|
      refusal = assert_raises(ArgumentError, "plans #{plans.map(&:plan_name).inspect}") do
        Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: plans, errors: [])
      end
      assert_match(/plan/i, refusal.message)
      assert_active_plan_refusal_does_not_leak_plan_values(refusal.message, plans)
    end
  end

  def test_active_builds_with_usable_plan_beside_plan_with_nil_coverage_start
    usable = synthetic_plan_for_active
    no_start = synthetic_plan_for_active(
      coverage_start: nil, payer_identifier: nil, plan_name: "SYN-PLAN-NO-START-7706"
    )
    response = Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [ usable, no_start ], errors: [])

    assert_predicate response, :active?
    assert_equal [ usable, no_start ], response.plans
    assert_empty response.errors
  end

  def test_active_refuses_when_errors_empty_lies_with_an_aaa_error_present
    plan = synthetic_plan_for_active
    aaa = synthetic_aaa_error
    deceptive_errors = DeceptiveEmptyErrorsArray.new([ aaa ])
    refusal = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [ plan ], errors: deceptive_errors)
    end
    assert_match(/error/i, refusal.message)
    refute_includes refusal.message, "72"
    refute_includes refusal.message, aaa.description
    refute_includes refusal.message, plan.plan_name
    refute_includes refusal.message, plan.group_number
  end

  def test_active_refuses_when_plans_any_lies_with_an_empty_plans_list
    deceptive_plans = DeceptiveNonemptyPlansArray.new([])
    refusal = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: deceptive_plans, errors: [])
    end
    assert_match(/plan/i, refusal.message)
  end

  def test_undetermined_and_inactive_need_no_plan
    assert_predicate Corvid::Rcm::EligibilityResponse.new(outcome: :inactive, plans: [], errors: []), :inactive?
    assert_predicate Corvid::Rcm::EligibilityResponse.new(outcome: :undetermined, plans: [], errors: []),
                     :undetermined?
  end

  def test_a_response_copies_plans_and_errors_so_caller_mutations_do_not_apply
    plan = synthetic_plan_for_active
    aaa = synthetic_aaa_error(code: "42", description: "SYN-AAA-DESC-UNIQUE-9903")
    plans = [ plan ]
    errors = [ aaa ]
    response = Corvid::Rcm::EligibilityResponse.new(outcome: :undetermined, plans: plans, errors: errors)

    plans.clear
    plans << synthetic_plan_for_active(plan_name: "SYN-PLAN-INTRUDER-9910")
    errors.clear
    errors << synthetic_aaa_error(code: "99", description: "SYN-INTRUDER-ERROR")

    assert_equal [ plan ], response.plans
    assert_equal [ aaa ], response.errors
  end

  def test_active_with_cannot_clear_plans_or_add_errors
    plan = synthetic_plan_for_active
    built = Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [ plan ], errors: [])
    aaa = synthetic_aaa_error

    clear_plans = assert_raises(ArgumentError) { built.with(plans: []) }
    assert_match(/plan/i, clear_plans.message)

    add_error = assert_raises(ArgumentError) { built.with(errors: [ aaa ]) }
    assert_match(/error/i, add_error.message)
    refute_includes add_error.message, "72"
  end

  def test_active_refusal_messages_do_not_include_plan_or_error_values
    plan = synthetic_plan_for_active(
      plan_name: "SYN-PLAN-LEAK-GUARD-6601", group_number: "GRP-LEAK-6601"
    )
    aaa = synthetic_aaa_error
    member = "M-0001"

    no_plan = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [], errors: [])
    end
    refute_includes no_plan.message, member
    refute_includes no_plan.message, plan.plan_name
    refute_includes no_plan.message, plan.group_number

    with_error = assert_raises(ArgumentError) do
      Corvid::Rcm::EligibilityResponse.new(outcome: :active, plans: [ plan ], errors: [ aaa ])
    end
    refute_includes with_error.message, member
    refute_includes with_error.message, "72"
    refute_includes with_error.message, aaa.description
    refute_includes with_error.message, plan.plan_name
    refute_includes with_error.message, plan.group_number
  end

  def test_each_outcome_answers_only_its_own_predicate
    active = active_response
    inactive = Corvid::Rcm::EligibilityResponse.new(outcome: :inactive)
    undetermined = Corvid::Rcm::EligibilityResponse.new(outcome: :undetermined)

    assert_equal [ true, false, false ], [ active.active?, active.inactive?, active.undetermined? ]
    assert_equal [ false, true, false ], [ inactive.active?, inactive.inactive?, inactive.undetermined? ]
    assert_equal [ false, false, true ], [ undetermined.active?, undetermined.inactive?, undetermined.undetermined? ]
  end

  def test_a_response_refuses_any_other_outcome
    [ nil, "active", :eligible, :unknown, true, false, "" ].each do |outcome|
      assert_raises(ArgumentError, "outcome #{outcome.inspect}") do
        Corvid::Rcm::EligibilityResponse.new(outcome: outcome)
      end
    end
  end

  def test_a_response_requires_an_outcome
    assert_raises(ArgumentError) { Corvid::Rcm::EligibilityResponse.new }
  end

  # -- EligibilityDates ------------------------------------------------------

  def test_dates_read_compact_and_dashed_forms
    assert_equal Date.new(2026, 12, 31), Corvid::Rcm::EligibilityDates.parse("20261231")
    assert_equal Date.new(2026, 12, 31), Corvid::Rcm::EligibilityDates.parse("2026-12-31")
  end

  def test_a_placeholder_end_date_is_nil_never_a_real_date
    %w[99991231 9999-12-31 99990101].each do |placeholder|
      assert_nil Corvid::Rcm::EligibilityDates.parse(placeholder), "#{placeholder} is a placeholder"
    end
  end

  def test_no_date_is_nil
    assert_nil Corvid::Rcm::EligibilityDates.parse(nil)
    assert_nil Corvid::Rcm::EligibilityDates.parse("")
  end

  def test_an_unparseable_date_raises_and_is_never_silently_nil
    %w[20261345 abc 2026-02-30].each do |garbage|
      error = assert_raises(ArgumentError, "#{garbage} is not a date") do
        Corvid::Rcm::EligibilityDates.parse(garbage)
      end
      refute_includes error.message, garbage
    end
  end

  # -- the interface ---------------------------------------------------------

  def test_the_interface_itself_refuses_to_pretend_it_checks_eligibility
    bare = Corvid::Rcm::ClearinghouseClient.new
    built = inquiry(member_identifier: "MBR-ACTIVE-0001")

    assert_raises(NotImplementedError) { bare.check_eligibility(built) }
  end

  def test_the_interface_refusal_does_not_leak_the_inquiry
    patient = "PT-TOKEN-DISTINCT-7731"
    member = "MBR-DISTINCT-4409"
    built = inquiry(patient_identifier: patient, member_identifier: member)

    error = assert_raises(NotImplementedError) { Corvid::Rcm::ClearinghouseClient.new.check_eligibility(built) }
    refute_includes error.message, patient
    refute_includes error.message, member
  end

  # -- loading ---------------------------------------------------------------

  def test_the_rcm_module_loads_the_eligibility_types_without_a_database
    script = <<~RUBY
      require "corvid/rcm"
      abort "EligibilityResponse missing" unless defined?(Corvid::Rcm::EligibilityResponse)
      abort "EligibilityInquiry missing" unless defined?(Corvid::Rcm::EligibilityInquiry)
      abort "ActiveRecord was loaded" unless defined?(ActiveRecord).nil?
      print "ok"
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-e", script, chdir: GEM_ROOT)

    assert_predicate status, :success?, stderr
    assert_equal "ok", stdout
  end

  def assert_active_plan_refusal_does_not_leak_plan_values(message, plans)
    plans.each do |plan|
      refute_includes message, plan.plan_name if plan.plan_name
      refute_includes message, plan.group_number if plan.group_number
      payer = plan.payer_identifier
      next unless payer.is_a?(String) && !payer.strip.empty?

      refute_includes message, payer
    end
  end

  # Arrays that lie about emptiness must not bypass :active evidence checks.
  class DeceptiveEmptyErrorsArray < Array
    def empty?
      true
    end
  end

  class DeceptiveNonemptyPlansArray < Array
    def any?(*)
      true
    end

    def all?(*)
      true
    end
  end
end
