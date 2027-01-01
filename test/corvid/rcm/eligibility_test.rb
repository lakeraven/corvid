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

  def test_each_outcome_answers_only_its_own_predicate
    active = Corvid::Rcm::EligibilityResponse.new(outcome: :active)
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

  def test_a_placeholder_end_date_is_open_ended_never_a_real_date
    open_ended = Corvid::Rcm::EligibilityDates::OPEN_ENDED
    %w[99991231 9999-12-31 99990101].each do |placeholder|
      assert_same open_ended, Corvid::Rcm::EligibilityDates.parse(placeholder), "#{placeholder} is open-ended"
    end
  end

  def test_a_real_compact_date_parses_including_2001_03_17
    assert_equal Date.new(2001, 3, 17), Corvid::Rcm::EligibilityDates.parse("20010317")
    assert_equal Date.new(2001, 3, 17), Corvid::Rcm::EligibilityDates.parse("2001-03-17")
  end

  def test_an_absent_end_date_is_refused_not_open_ended
    [ nil, "" ].each do |absent|
      assert_raises(Corvid::Rcm::EligibilityDates::UndeterminedDate) do
        Corvid::Rcm::EligibilityDates.parse(absent)
      end
    end
  end

  def test_whitespace_only_end_date_is_refused_not_open_ended
    error = assert_raises(Corvid::Rcm::EligibilityDates::UndeterminedDate) do
      Corvid::Rcm::EligibilityDates.parse("   ")
    end
    refute_includes error.message, "   "
  end

  def test_a_non_string_end_date_is_refused_not_open_ended
    assert_raises(Corvid::Rcm::EligibilityDates::UndeterminedDate) do
      Corvid::Rcm::EligibilityDates.parse(20_271_231)
    end
  end

  def test_an_unparseable_date_raises_undetermined_and_is_never_silently_nil
    %w[20261345 abc 2026-02-30 2027-13-01].each do |garbage|
      error = assert_raises(Corvid::Rcm::EligibilityDates::UndeterminedDate, "#{garbage} is not a date") do
        Corvid::Rcm::EligibilityDates.parse(garbage)
      end
      refute_includes error.message, garbage
    end
  end

  def test_refused_end_dates_never_return_the_open_ended_marker
    open_ended = Corvid::Rcm::EligibilityDates::OPEN_ENDED
    [ nil, "", "   " ].each do |absent|
      assert_raises(Corvid::Rcm::EligibilityDates::UndeterminedDate) do
        result = Corvid::Rcm::EligibilityDates.parse(absent)
        refute_same open_ended, result
      end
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
end
