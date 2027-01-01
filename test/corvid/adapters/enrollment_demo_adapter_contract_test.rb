# frozen_string_literal: true

require "minitest/autorun"
require "ostruct"
require "active_support/all"
require "corvid/adapters/enrollment_demo_adapter"
require_relative "../../support/adapter_contract_tests"
require_relative "../../support/port_contract_tests"
require_relative "../../support/claims_intake_contract_docs"

class Corvid::Adapters::EnrollmentDemoAdapterContractTest < Minitest::Test
  include AdapterContractTests
  include PortContractTests

  def contract_adapter
    @adapter
  end

  def contract_unsupported
    CLAIMS_INTAKE_CONTRACT_UNSUPPORTED
  end

  IN_MEMORY_NO_FAILED_SEARCH_REASON =
    "in-memory adapter has no transport layer whose search can fail (nil unknown)".freeze

  def contract_declined_list_read_failed_search
    AdapterContractTests::LIST_SEARCH_READS.index_with { IN_MEMORY_NO_FAILED_SEARCH_REASON }
  end

  def contract_claimed_port_inherited_defaults
    {
      get_obligations: "MockAdapter does not override get_obligations; inherits Ports::Budget's [] default. " \
                       "Tracked in #1071"
    }
  end

  def contract_seed!(coverage_answer_as_of: nil)
    adapter = contract_adapter
    adapter.reset!
    adapter.send(:seed!)

    stored_text = "TEST CONTRACT NOTE"
    text_token = adapter.store_text(case_token: "ct_contract_001", kind: :note, text: stored_text)
    adapter.add_patient(
      "pt_contract_002",
      display_name: "TEST,PATIENT 002",
      dob: Date.new(1990, 5, 5),
      sex: "M",
      ssn_last4: "0002",
      birthplace: "TEST CITY, WA"
    )
    adapter.add_enrollment(
      "pt_contract_002",
      enrolled: true,
      membership_number: "TEST-CONTRACT-002",
      tribe_name: "TEST TRIBE",
      tribe_code: "TST",
      member_status: "enrolled"
    )
    medicaid = {
      coverage_type: "medicaid",
      payer_identifier: "MOCK_PAYER",
      payer_name: "MOCK MEDICAID PAYER",
      plan_name: "Mock Medicaid",
      eligible: true
    }
    medicaid[:as_of] = coverage_answer_as_of if coverage_answer_as_of
    adapter.add_coverage("pt-demo-enrolled", medicaid)
    adapter.add_coverage(
      "pt-demo-enrolled",
      coverage_type: "va_benefits",
      payer_identifier: "MOCK_VA_PAYER",
      payer_name: "MOCK VA PAYER",
      plan_name: "Mock VA",
      eligible: false
    )
    adapter.add_enrollment(
      "pt-demo-enrolled",
      enrolled: true,
      membership_number: "TEST-10042",
      tribe_name: "Test Tribe",
      tribe_code: "TST",
      member_status: "enrolled",
      blood_quantum: { fraction: "1/4" },
      confidence: :verified
    )
    adapter.add_referral(
      "rf_contract_001",
      patient_identifier: "pt-demo-enrolled",
      status: "pending",
      reason_token: text_token,
      estimated_cost: 500.0,
      medical_priority_level: 3,
      authorization_number: nil,
      emergent: false,
      urgent: false,
      chs_approval_status: "P",
      service_requested: "TEST,CONTRACT SERVICE",
      requesting_provider_identifier: "pr-demo-001"
    )
    adapter.add_care_team(
      "pt-demo-enrolled",
      [
        {
          practitioner_identifier: "pr-demo-001",
          role: "practitioner",
          name: "DEMO CARE TEAM",
          status: "active"
        }
      ]
    )
    obligation = adapter.create_obligation("rf_contract_001", 100.0)
    payment = adapter.process_payment(
      amount_cents: 100,
      patient_identifier: "pt-demo-enrolled",
      description: "TEST CONTRACT PAYMENT"
    )
    adapter.add_claim(
      "clm_contract_001",
      status: "accepted",
      paid_amount: 50.0,
      adjustment_amount: 0.0,
      paid_date: Date.new(2026, 1, 1)
    )
    adapter.add_claim_line(
      "pt-demo-enrolled",
      Corvid::ClaimLineReference.new(
        claim_identifier: "clm_contract_001",
        patient_identifier: "pt-demo-enrolled",
        provider_identifier: "pr_contract_001",
        procedure_code: "99213",
        procedure_display: "TEST VISIT",
        serviced_date: Date.new(2026, 1, 1),
        billed_amount: 100.0,
        currency: "USD",
        sequence: 1
      )
    )

    {
      patient_identifier: "pt-demo-enrolled",
      patient_identifier_tribal_no_confidence: "pt_contract_002",
      unknown_patient_identifier: "pt_contract_unknown",
      patient_search_query: "ENROLLED",
      practitioner_identifier: "pr-demo-001",
      unknown_practitioner_identifier: "pr_contract_unknown",
      practitioner_search_query: "PRC MANAGER",
      referral_identifier: "rf_contract_001",
      unknown_referral_identifier: "rf_contract_unknown",
      text_token: text_token,
      stored_text: stored_text,
      case_token: "ct_contract_001",
      obligation_identifier: obligation.id,
      unknown_obligation_identifier: "obl_contract_unknown",
      payment_identifier: payment[:payment_identifier],
      unknown_payment_identifier: "pay_contract_unknown",
      claim_identifier: "clm_contract_001",
      payer_identifier: "MOCK_PAYER",
      unknown_payer_identifier: "PAYER_CONTRACT_UNKNOWN",
      payer_search_query: "Mock Payer",
      coverage_resource_type: "medicaid",
      other_resource_type: "medicare_a",
      inactive_coverage_resource_type: "va_benefits",
      dereference_tokens: %w[pt-demo-enrolled rf_contract_001]
    }
  end

  def setup
    @adapter = Corvid::Adapters::EnrollmentDemoAdapter.new
    @adapter.reset!
    @adapter.send(:seed!)
  end
end
