# frozen_string_literal: true

require "minitest/autorun"
require "bigdecimal"
require "date"
require "corvid/adapters/mock_adapter"
require "corvid/rcm"

class Corvid::Adapters::MockAdapterCheckEligibilityTest < Minitest::Test
  PATIENT = "pt_elig_001"
  PAYER = "MOCK_PAYER"
  OTHER_PAYER = "OTHER_PAYER"
  SERVICE_TYPE = "98"
  DATE_OF_SERVICE = Date.new(2026, 6, 15)

  def setup
    @adapter = Corvid::Adapters::MockAdapter.new
    @adapter.reset!
    @adapter.add_patient(PATIENT, display_name: "TEST,PATIENT", dob: Date.new(1980, 1, 1), sex: "F")
  end

  def check(**overrides)
    @adapter.check_eligibility(
      patient_identifier: overrides.fetch(:patient_identifier, PATIENT),
      payer_identifier: overrides.fetch(:payer_identifier, PAYER),
      service_type_code: overrides.fetch(:service_type_code, SERVICE_TYPE),
      date_of_service: overrides.fetch(:date_of_service, DATE_OF_SERVICE)
    )
  end

  def test_active_with_benefits_scenario
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :active_with_benefits)
    response = check

    assert response.active?
    assert_equal :determined, response.determination
    assert_nil response.reason
    assert_equal "MBR0001", response.member_identifier
    assert_equal "GRP0001", response.group_number
    assert_equal "EXAMPLE GOLD PLAN", response.plan_name
    assert_equal Date.new(2026, 1, 1), response.coverage_start
    assert_equal Date.new(2026, 12, 31), response.coverage_end
    assert_equal BigDecimal("25"), response.copay
    assert_equal BigDecimal("500"), response.deductible
    assert_equal BigDecimal("0.2"), response.coinsurance
    assert_equal BigDecimal("2000"), response.oop_max
    refute response.dual_eligible?
    refute response.coordination_of_benefits?
  end

  def test_inactive_scenario
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :inactive)
    response = check(date_of_service: Date.new(2026, 6, 1))

    refute response.active?
    assert_equal false, response.active
    assert_equal :determined, response.determination
    assert_nil response.reason
    assert_nil response.copay
    assert_nil response.deductible
  end

  def test_invalid_member_id_scenario
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :invalid_member_id)
    response = check

    refute response.active?
    assert_equal :could_not_determine, response.determination
    assert_equal :invalid_member_id, response.reason
    assert_nil response.copay
  end

  def test_unparseable_scenario_returns_undetermined_without_raising
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :unparseable)
    response = check

    refute response.active?
    assert_equal :could_not_determine, response.determination
    assert_equal :unparseable, response.reason
    assert_nil response.copay
  end

  def test_payer_timeout_scenario_has_no_271
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :payer_timeout)
    response = check

    refute response.active?
    assert_equal :payer_timeout, response.reason
    assert_nil response.member_identifier
  end

  def test_dual_eligible_scenario
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :dual_eligible)
    response = check

    assert response.active?
    assert response.dual_eligible?
    assert_includes response.insurance_types, "MA"
    assert_includes response.insurance_types, "MC"
  end

  def test_coordination_of_benefits_scenario
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :coordination_of_benefits)
    response = check

    assert response.coordination_of_benefits?
    refute_empty response.other_payers
    payer = response.other_payers.first
    assert_equal "HM", payer[:insurance_type]
    assert_equal "EXAMPLE OTHER PAYER", payer[:name]
  end

  def test_unseeded_patient_is_undetermined
    response = check(patient_identifier: "pt_unseeded")

    refute response.active?
    assert_equal :no_response, response.reason
  end

  def test_wrong_payer_for_seeded_patient_is_undetermined
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :active_with_benefits)
    response = check(payer_identifier: OTHER_PAYER)

    refute response.active?
    refute_equal true, response.active
    assert_equal :no_response, response.reason
  end

  def test_blank_request_fields_are_undetermined
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :active_with_benefits)

    [
      { patient_identifier: "" },
      { payer_identifier: "   " },
      { service_type_code: nil },
      { date_of_service: nil }
    ].each do |override|
      response = check(**override)
      refute response.active?, override.inspect
      assert_equal :missing_request_data, response.reason, override.inspect
    end
  end

  def test_non_date_date_of_service_is_missing_request_data
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :active_with_benefits)

    [ "2026-06-15", 20_260_615 ].each do |date_of_service|
      response = check(date_of_service: date_of_service)
      refute response.active?, date_of_service.inspect
      assert_equal :missing_request_data, response.reason, date_of_service.inspect
    end
  end

  # -- spec seat amendment 5 (gate round 3) ------------------------------------

  def test_invalid_requested_service_type_codes_are_missing_request_data
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :active_with_benefits)

    %w[al 098].each do |service_type_code|
      response = check(service_type_code: service_type_code)
      refute response.active?, service_type_code.inspect
      assert_equal :missing_request_data, response.reason, service_type_code.inspect
    end
  end

  def test_invalid_utf8_request_fields_are_missing_request_data_without_raising
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :active_with_benefits)
    invalid_utf8 = "\xFF".dup.force_encoding("UTF-8")

    [
      { patient_identifier: invalid_utf8 },
      { payer_identifier: invalid_utf8 },
      { service_type_code: invalid_utf8 }
    ].each do |override|
      response = check(**override)
      refute response.active?, override.keys.inspect
      assert_equal :missing_request_data, response.reason, override.keys.inspect
    end
  end

  def test_utf16le_service_type_code_is_missing_request_data_without_raising
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :active_with_benefits)
    response = check(service_type_code: "98".encode("UTF-16LE"))

    refute response.active?
    assert_equal :missing_request_data, response.reason
  end

  def test_reset_clears_eligibility_scenarios
    @adapter.add_eligibility_scenario(PATIENT, PAYER, :active_with_benefits)
    assert check.active?

    @adapter.reset!
    response = check
    refute response.active?
    assert_equal :no_response, response.reason
  end
end
