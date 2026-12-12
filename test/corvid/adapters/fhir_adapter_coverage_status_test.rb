# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "active_support/all"
require "corvid/adapters/fhir_adapter"

class Corvid::Adapters::FhirAdapterCoverageStatusTest < Minitest::Test
  PATIENT_ID = "pt_cov_status_001"

  def setup
    @adapter = Corvid::Adapters::FhirAdapter.new(base_url: "https://fhir.example.com/r4")
  end

  def test_active_medicaid_coverage_alone_is_eligible
    bundle = bundle_with(medicaid_coverage(status: "active"))
    @adapter.stub(:fhir_search, bundle) do
      result = @adapter.verify_eligibility(PATIENT_ID, "medicaid")
      assert_equal true, result[:eligible]
    end
  end

  def test_cancelled_medicaid_coverage_alone_is_not_eligible
    bundle = bundle_with(medicaid_coverage(status: "cancelled"))
    @adapter.stub(:fhir_search, bundle) do
      result = @adapter.verify_eligibility(PATIENT_ID, "medicaid")
      assert_equal false, result[:eligible]
    end
  end

  def test_cancelled_before_active_uses_active_coverage_fields
    cancelled_first = medicaid_coverage(
      status: "cancelled",
      id: "cov_med_cancelled_first",
      payor: "TEST CANCELLED PAYER",
      period: { "start" => "2020-01-01", "end" => "2021-12-31" }
    )
    active_second = medicaid_coverage(
      status: "active",
      id: "cov_med_active_second",
      payor: "TEST MEDICAID PAYER",
      period: { "start" => "2024-06-01", "end" => "2025-05-31" }
    )
    bundle = bundle_with(cancelled_first, active_second)
    @adapter.stub(:fhir_search, bundle) do
      result = @adapter.verify_eligibility(PATIENT_ID, "medicaid")
      assert_equal true, result[:eligible]
      assert_equal "TEST MEDICAID PAYER", result[:payer_name]
      assert_equal Date.new(2024, 6, 1), result[:coverage_start]
      assert_equal Date.new(2025, 5, 31), result[:coverage_end]
    end
  end

  def test_draft_medicaid_coverage_alone_is_undetermined
    bundle = bundle_with(medicaid_coverage(status: "draft"))
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT_ID, "medicaid")
    end
  end

  def test_entered_in_error_medicaid_coverage_alone_is_undetermined
    bundle = bundle_with(medicaid_coverage(status: "entered-in-error"))
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT_ID, "medicaid")
    end
  end

  def test_missing_status_medicaid_coverage_is_undetermined
    bundle = bundle_with(medicaid_coverage_without_status)
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT_ID, "medicaid")
    end
  end

  def test_unknown_status_medicaid_coverage_is_undetermined
    bundle = bundle_with(medicaid_coverage(status: "suspended"))
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT_ID, "medicaid")
    end
  end

  def test_cancelled_plus_draft_medicaid_is_undetermined
    bundle = bundle_with(
      medicaid_coverage(status: "cancelled", id: "cov_med_cancelled_mix"),
      medicaid_coverage(status: "draft", id: "cov_med_draft_mix")
    )
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT_ID, "medicaid")
    end
  end

  def test_other_coverage_type_status_does_not_affect_medicaid_answer
    bundle = bundle_with(
      medicare_coverage(status: "active"),
      medicaid_coverage(status: "cancelled")
    )
    @adapter.stub(:fhir_search, bundle) do
      result = @adapter.verify_eligibility(PATIENT_ID, "medicaid")
      assert_equal false, result[:eligible]
    end
  end

  def test_no_matching_coverage_type_is_undetermined
    bundle = bundle_with(medicare_coverage(status: "active"))
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT_ID, "medicaid")
    end
  end

  private

  def bundle_with(*coverages)
    {
      "resourceType" => "Bundle",
      "entry" => coverages.map { |coverage| { "resource" => coverage } }
    }
  end

  def medicaid_coverage(status:, id: "cov_med_status_001", payor: "TEST MEDICAID PAYER", period: nil)
    resource = {
      "resourceType" => "Coverage",
      "id" => id,
      "status" => status,
      "type" => { "coding" => [ { "code" => "MCDSC" } ] },
      "payor" => [ { "display" => payor } ]
    }
    resource["period"] = period if period
    resource
  end

  def medicaid_coverage_without_status
    {
      "resourceType" => "Coverage",
      "id" => "cov_med_no_status",
      "type" => { "coding" => [ { "code" => "MCDSC" } ] },
      "payor" => [ { "display" => "TEST MEDICAID PAYER" } ]
    }
  end

  def medicare_coverage(status:, id: "cov_mcr_status_001", payor: "TEST MEDICARE PAYER")
    {
      "resourceType" => "Coverage",
      "id" => id,
      "status" => status,
      "type" => { "coding" => [ { "code" => "MCRSC" } ] },
      "payor" => [ { "display" => payor } ]
    }
  end
end
