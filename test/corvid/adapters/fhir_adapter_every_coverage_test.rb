# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require "active_support/all"
require "corvid/adapters/fhir_adapter"

class Corvid::Adapters::FhirAdapterEveryCoverageTest < Minitest::Test
  IN_PERIOD = { "start" => "2001-01-01", "end" => "2999-03-17" }.freeze
  ENDED_PERIOD = { "start" => "2001-01-01", "end" => "2001-03-17" }.freeze
  PATIENT = "pt_every_cov_001"

  def setup
    @adapter = Corvid::Adapters::FhirAdapter.new(base_url: "https://fhir.example.com/r4")
  end

  # Issue #1234: cancelled Medicaid before an in-period active one must not deny.

  def test_verify_eligibility_cancelled_medicaid_then_active_is_eligible
    bundle = bundle_for(
      medicaid_coverage("cov_cancelled_first", status: "cancelled", period: IN_PERIOD,
                        payer: "TEST OLD PAYER", policy: "TEST-POLICY-OLD"),
      medicaid_coverage("cov_active_second", status: "active", period: IN_PERIOD,
                        payer: "TEST CURRENT PAYER", policy: "TEST-POLICY-CURRENT")
    )
    result = verify(bundle)
    assert_equal true, result[:eligible]
    assert_equal "TEST CURRENT PAYER", result[:payer_name]
    assert_equal "TEST-POLICY-CURRENT", result[:policy_number]
  end

  def test_verify_eligibility_active_medicaid_then_cancelled_is_eligible
    bundle = bundle_for(
      medicaid_coverage("cov_active_first", status: "active", period: IN_PERIOD),
      medicaid_coverage("cov_cancelled_second", status: "cancelled", period: IN_PERIOD)
    )
    result = verify(bundle)
    assert_equal true, result[:eligible]
  end

  def test_verify_eligibility_active_medicaid_ended_is_ineligible
    bundle = bundle_for(medicaid_coverage("cov_ended", status: "active", period: ENDED_PERIOD))
    result = verify(bundle)
    assert_equal false, result[:eligible]
    assert_equal Date.new(2001, 1, 1), result[:coverage_start]
    assert_equal Date.new(2001, 3, 17), result[:coverage_end]
  end

  def test_verify_eligibility_no_matching_coverage_is_nil
    bundle = bundle_for(
      medicaid_coverage("cov_medicare_only", type_code: "MCRSC")
    )
    assert_nil verify(bundle, type: "medicaid")
  end

  def test_verify_eligibility_matching_coverage_without_status_is_nil
    cov = medicaid_coverage("cov_no_status", period: IN_PERIOD)
    cov.delete("status")
    bundle = bundle_for(cov)
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_bundle_entry_with_non_hash_resource_does_not_raise
    bundle = {
      "resourceType" => "Bundle",
      "entry" => [
        { "resource" => [ 1 ] },
        { "resource" => medicaid_coverage("cov_active_after_garbage", status: "active", period: IN_PERIOD,
                                           payer: "TEST CURRENT PAYER", policy: "TEST-POLICY-CURRENT") }
      ]
    }
    result = nil
    @adapter.stub(:fhir_search, bundle) do
      result = @adapter.verify_eligibility(PATIENT, "medicaid")
    end
    assert_equal true, result[:eligible]
    assert_equal "TEST CURRENT PAYER", result[:payer_name]
  end

  def test_verify_eligibility_non_hash_bundle_entry_with_active_in_period_is_eligible
    bundle = {
      "resourceType" => "Bundle",
      "entry" => [
        "not-an-entry",
        { "resource" => medicaid_coverage("cov_active", status: "active", period: IN_PERIOD) }
      ]
    }
    result = nil
    @adapter.stub(:fhir_search, bundle) do
      result = @adapter.verify_eligibility(PATIENT, "medicaid")
    end
    assert_equal true, result[:eligible]
  end

  def test_verify_eligibility_only_non_hash_bundle_entry_is_nil_without_raise
    bundle = {
      "resourceType" => "Bundle",
      "entry" => [ "not-an-entry" ]
    }
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT, "medicaid")
    end
  end

  def test_verify_eligibility_entered_in_error_coverage_is_ignored
    bundle = bundle_for(
      medicaid_coverage("cov_eie", status: "entered-in-error", period: IN_PERIOD)
    )
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_entered_in_error_before_active_uses_active
    bundle = bundle_for(
      medicaid_coverage("cov_eie", status: "entered-in-error", period: IN_PERIOD),
      medicaid_coverage("cov_active", status: "active", period: IN_PERIOD)
    )
    result = verify(bundle)
    assert_equal true, result[:eligible]
  end

  # entered-in-error was never valid, so no other field of it is read.
  { "missing" => nil, "malformed" => { "coding" => [ { "code" => nil } ] } }.each do |label, type|
    define_method("test_verify_eligibility_entered_in_error_with_#{label}_type_beside_cancelled_is_ineligible") do
      erroneous = medicaid_coverage("cov_eie", status: "entered-in-error", period: IN_PERIOD)
      type ? erroneous["type"] = type : erroneous.delete("type")
      cancelled = medicaid_coverage("cov_cancelled", status: "cancelled", period: IN_PERIOD)

      result = verify(bundle_for(erroneous, cancelled))

      assert_equal false, result[:eligible]
    end
  end

  def test_verify_eligibility_prefers_in_period_active_with_period_start_when_several_qualify
    bundle = bundle_for(
      medicaid_coverage("cov_no_start", status: "active", period: { "end" => "2999-03-17" },
                        payer: "TEST NO START", policy: "TEST-NO-START"),
      medicaid_coverage("cov_with_start", status: "active", period: IN_PERIOD,
                        payer: "TEST WITH START", policy: "TEST-WITH-START")
    )
    result = verify(bundle)
    assert_equal true, result[:eligible]
    assert_equal "TEST WITH START", result[:payer_name]
    assert_equal "TEST-WITH-START", result[:policy_number]
  end

  def test_verify_eligibility_unreadable_status_returns_nil
    bundle = bundle_for(medicaid_coverage("cov_unknown_status", status: "unknown", period: IN_PERIOD))
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_active_with_non_hash_period_returns_nil
    cov = medicaid_coverage("cov_bad_period", status: "active", period: "not-a-hash")
    bundle = bundle_for(cov)
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_active_with_unparseable_period_bound_returns_nil
    cov = medicaid_coverage("cov_bad_date", status: "active",
                            period: { "start" => "2001-13-40", "end" => "2999-03-17" })
    bundle = bundle_for(cov)
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_active_with_start_after_end_returns_nil
    cov = medicaid_coverage("cov_inverted", status: "active",
                            period: { "start" => "2999-03-17", "end" => "2001-03-17" })
    bundle = bundle_for(cov)
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_malformed_type_on_matching_coverage_returns_nil
    cov = medicaid_coverage("cov_bad_type", status: "active", period: IN_PERIOD)
    cov["type"] = { "coding" => [ { "code" => nil } ] }
    bundle = bundle_for(cov)
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_cancelled_only_with_malformed_period_is_ineligible
    cov = medicaid_coverage("cov_cancelled_bad_period", status: "cancelled",
                            period: { "start" => "2026-13", "end" => "not-a-date" })
    bundle = bundle_for(cov)
    result = verify(bundle)
    assert_equal false, result[:eligible]
    assert_nil result[:coverage_start]
    assert_nil result[:coverage_end]
  end

  def test_verify_eligibility_draft_only_is_ineligible
    bundle = bundle_for(medicaid_coverage("cov_draft", status: "draft", period: IN_PERIOD))
    result = verify(bundle)
    assert_equal false, result[:eligible]
  end

  def test_verify_eligibility_year_month_partial_dates_treat_whole_month_as_in_period
    cov = medicaid_coverage("cov_partial", status: "active",
                            period: { "start" => "2001-03", "end" => "2999-03" })
    bundle = bundle_for(cov)
    result = verify(bundle)
    assert_equal true, result[:eligible]
    assert_equal Date.new(2001, 3, 1), result[:coverage_start]
    assert_equal Date.new(2999, 3, 31), result[:coverage_end]
  end

  def test_verify_eligibility_ineligible_aggregates_active_out_of_period_dates
    bundle = bundle_for(
      medicaid_coverage("cov_a", status: "active",
                        period: { "start" => "2001-01-01", "end" => "2001-06-30" },
                        payer: "TEST PAYER A", policy: "TEST-A"),
      medicaid_coverage("cov_b", status: "active",
                        period: { "start" => "2001-04-01", "end" => "2001-09-30" })
    )
    result = verify(bundle)
    assert_equal false, result[:eligible]
    assert_equal Date.new(2001, 1, 1), result[:coverage_start]
    assert_equal Date.new(2001, 9, 30), result[:coverage_end]
    assert_equal "TEST PAYER A", result[:payer_name]
    assert_equal "TEST-A", result[:policy_number]
  end

  def test_verify_eligibility_multiple_active_out_of_period_all_unbounded_on_one_side_is_nil
    bundle = bundle_for(
      medicaid_coverage("cov_no_start", status: "active", period: { "end" => "2001-03-17" }),
      medicaid_coverage("cov_no_end", status: "active", period: { "start" => "2999-03-17" })
    )
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_cancelled_unreadable_among_active_in_period_still_eligible
    bundle = bundle_for(
      medicaid_coverage("cov_cancelled", status: "cancelled", period: IN_PERIOD),
      medicaid_coverage("cov_no_status", period: IN_PERIOD).tap { |c| c.delete("status") },
      medicaid_coverage("cov_active", status: "active", period: IN_PERIOD,
                        payer: "TEST WINNER", policy: "TEST-WIN")
    )
    result = verify(bundle)
    assert_equal true, result[:eligible]
    assert_equal "TEST WINNER", result[:payer_name]
  end

  def test_verify_eligibility_no_active_only_cancelled_uses_first_match_fields
    bundle = bundle_for(
      medicaid_coverage("cov_first", status: "cancelled",
                        period: { "start" => "2001-02-01", "end" => "2001-08-01" },
                        payer: "TEST FIRST", policy: "TEST-FIRST"),
      medicaid_coverage("cov_second", status: "cancelled",
                        period: { "start" => "2001-03-01", "end" => "2001-09-01" },
                        payer: "TEST SECOND", policy: "TEST-SECOND")
    )
    result = verify(bundle)
    assert_equal false, result[:eligible]
    assert_equal "TEST FIRST", result[:payer_name]
    assert_equal Date.new(2001, 2, 1), result[:coverage_start]
  end

  def test_verify_eligibility_cancelled_with_active_coverage_missing_type_returns_nil
    active_no_type = medicaid_coverage("cov_active_no_type", status: "active", period: IN_PERIOD)
    active_no_type.delete("type")
    bundle = bundle_for(
      medicaid_coverage("cov_cancelled", status: "cancelled", period: IN_PERIOD),
      active_no_type
    )
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_cancelled_with_malformed_type_coverages_returns_nil
    type_string = medicaid_coverage("cov_type_string", status: "active", period: IN_PERIOD)
    type_string["type"] = "MCDSC"
    coding_not_array = medicaid_coverage("cov_coding_bad", status: "active", period: IN_PERIOD)
    coding_not_array["type"] = { "coding" => "not-array" }
    bundle = bundle_for(
      medicaid_coverage("cov_cancelled", status: "cancelled", period: IN_PERIOD),
      type_string,
      coding_not_array
    )
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_cancelled_with_non_hash_resource_entry_returns_nil
    bundle = {
      "resourceType" => "Bundle",
      "entry" => [
        { "resource" => medicaid_coverage("cov_cancelled", status: "cancelled", period: IN_PERIOD) },
        { "resource" => [ 1 ] }
      ]
    }
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT, "medicaid")
    end
  end

  def test_verify_eligibility_sole_active_medicaid_integer_period_bound_returns_nil
    cov = medicaid_coverage("cov_int_end", status: "active",
                            period: { "start" => "2001-01-01", "end" => 2001 })
    bundle = bundle_for(cov)
    assert_nil verify(bundle)
  end

  def test_verify_eligibility_sole_active_medicaid_without_period_is_eligible
    cov = medicaid_coverage("cov_no_period", status: "active")
    cov.delete("period")
    bundle = bundle_for(cov)
    result = verify(bundle)
    assert_equal true, result[:eligible]
  end

  def test_verify_eligibility_operation_outcome_does_not_block_cancelled_only_ineligible
    bundle = {
      "resourceType" => "Bundle",
      "entry" => [
        { "resource" => { "resourceType" => "OperationOutcome", "issue" => [ { "severity" => "information" } ] } },
        { "resource" => medicaid_coverage("cov_cancelled_only", status: "cancelled", period: IN_PERIOD) }
      ]
    }
    @adapter.stub(:fhir_search, bundle) do
      result = @adapter.verify_eligibility(PATIENT, "medicaid")
      assert_equal false, result[:eligible]
    end
  end

  def test_verify_eligibility_cancelled_medicaid_plus_incomplete_operation_outcome_is_nil
    bundle = {
      "resourceType" => "Bundle",
      "entry" => [
        { "resource" => medicaid_coverage("cov_cancelled_only", status: "cancelled", period: IN_PERIOD) },
        { "resource" => {
          "resourceType" => "OperationOutcome",
          "issue" => [ { "severity" => "error", "code" => "incomplete" } ]
        } }
      ]
    }
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT, "medicaid")
    end
  end

  def test_verify_eligibility_active_in_period_medicaid_plus_incomplete_operation_outcome_is_eligible
    bundle = {
      "resourceType" => "Bundle",
      "entry" => [
        { "resource" => medicaid_coverage("cov_active", status: "active", period: IN_PERIOD) },
        { "resource" => {
          "resourceType" => "OperationOutcome",
          "issue" => [ { "severity" => "error", "code" => "incomplete" } ]
        } }
      ]
    }
    @adapter.stub(:fhir_search, bundle) do
      result = @adapter.verify_eligibility(PATIENT, "medicaid")
      assert_equal true, result[:eligible]
    end
  end

  def test_verify_eligibility_sole_active_in_period_medicaid_string_payor_is_eligible_without_payer_name
    cov = medicaid_coverage("cov_string_payor", status: "active", period: IN_PERIOD)
    cov["payor"] = "not-a-reference-array"
    bundle = bundle_for(cov)
    result = verify(bundle)
    assert_equal true, result[:eligible]
    assert_nil result[:payer_name]
  end

  def test_verify_eligibility_sole_active_in_period_medicaid_non_hash_payor_element_is_eligible_without_payer_name
    cov = medicaid_coverage("cov_bad_payor_elem", status: "active", period: IN_PERIOD)
    cov["payor"] = [ "x" ]
    bundle = bundle_for(cov)
    result = verify(bundle)
    assert_equal true, result[:eligible]
    assert_nil result[:payer_name]
  end

  def test_verify_eligibility_cancelled_medicaid_then_active_matching_mcdsc_in_later_coding_is_eligible
    active_dual_type = medicaid_coverage("cov_active_dual_type", status: "active", period: IN_PERIOD,
                                             payer: "TEST CURRENT PAYER", policy: "TEST-POLICY-CURRENT")
    active_dual_type["type"] = { "coding" => [ { "code" => "LOCAL-PLAN" }, { "code" => "MCDSC" } ] }
    bundle = bundle_for(
      medicaid_coverage("cov_cancelled_first", status: "cancelled", period: IN_PERIOD),
      active_dual_type
    )
    result = verify(bundle)
    assert_equal true, result[:eligible]
    assert_equal "TEST CURRENT PAYER", result[:payer_name]
    assert_equal "TEST-POLICY-CURRENT", result[:policy_number]
  end

  def test_verify_eligibility_cancelled_medicaid_plus_bundle_entry_missing_resource_is_nil
    bundle = {
      "resourceType" => "Bundle",
      "entry" => [
        { "resource" => medicaid_coverage("cov_cancelled_only", status: "cancelled", period: IN_PERIOD) },
        { "fullUrl" => "Coverage/cov-ref" }
      ]
    }
    @adapter.stub(:fhir_search, bundle) do
      assert_nil @adapter.verify_eligibility(PATIENT, "medicaid")
    end
  end

  def test_verify_eligibility_active_medicaid_plus_bundle_entry_missing_resource_is_eligible
    bundle = {
      "resourceType" => "Bundle",
      "entry" => [
        { "resource" => medicaid_coverage("cov_active", status: "active", period: IN_PERIOD,
                                           payer: "TEST CURRENT PAYER", policy: "TEST-POLICY-CURRENT") },
        { "fullUrl" => "Coverage/cov-ref" }
      ]
    }
    @adapter.stub(:fhir_search, bundle) do
      result = @adapter.verify_eligibility(PATIENT, "medicaid")
      assert_equal true, result[:eligible]
      assert_equal "TEST CURRENT PAYER", result[:payer_name]
    end
  end

  private

  def verify(bundle, patient: PATIENT, type: "medicaid")
    @adapter.stub(:fhir_search, bundle) do
      @adapter.verify_eligibility(patient, type)
    end
  end

  def bundle_for(*coverages)
    {
      "resourceType" => "Bundle",
      "entry" => coverages.map { |resource| { "resource" => resource } }
    }
  end

  def medicaid_coverage(id, status: "active", period: IN_PERIOD, payer: "TEST PAYER",
                        policy: "TEST-POLICY-001", type_code: "MCDSC")
    {
      "resourceType" => "Coverage",
      "id" => id,
      "status" => status,
      "type" => { "coding" => [ { "code" => type_code } ] },
      "payor" => [ { "display" => payer } ],
      "subscriberId" => policy,
      "period" => period
    }
  end
end
