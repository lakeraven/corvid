# frozen_string_literal: true

class EligibilityDashboardRaisingEdiAdapter
  def check_eligibility_detailed(_patient, _payer)
    raise EligibilityDashboardSyntheticEdiTimeout, "timeout for TEST,PATIENT 001 ssn 0001"
  end
end

class EligibilityDashboardSyntheticEdiTimeout < StandardError
end

Given("the eligibility EDI dashboard edi adapter is reset") do
  @saved_eligibility_dashboard_edi_adapter = Corvid.configuration.edi_adapter
  @saved_eligibility_dashboard_phi_sanitizer = Corvid.configuration.phi_sanitizer
  Corvid.configuration.edi_adapter = nil
end

Given("the eligibility EDI dashboard uses a fresh MockAdapter as edi adapter") do
  Corvid.configuration.edi_adapter = Corvid::Adapters::MockAdapter.new
end

Given("MockAdapter coverage for demo patient {string} and payer {string} is eligible") do |patient, payer|
  adapter = Corvid.configuration.edi_adapter
  assert adapter.is_a?(Corvid::Adapters::MockAdapter), "expected MockAdapter edi adapter"
  adapter.add_coverage(patient, payer_identifier: payer, eligible: true)
end

Given("the eligibility EDI dashboard edi adapter raises a synthetic timeout") do
  Corvid.configuration.edi_adapter = EligibilityDashboardRaisingEdiAdapter.new
end

When("I query eligibility EDI dashboard adapter status for tenant {string}") do |tenant|
  @eligibility_dashboard_adapter_status =
    Corvid::EligibilityDashboardService.adapter_status(tenant: tenant)
end

When("I run the eligibility EDI dashboard demo check for tenant {string}") do |tenant|
  @eligibility_dashboard_demo_result =
    Corvid::EligibilityDashboardService.demo_eligibility_check(
      tenant: tenant,
      patient_identifier: Corvid::EligibilityDashboardService::DEMO_PATIENT_IDENTIFIER
    )
end

When("I run the eligibility EDI dashboard demo check for tenant {string} with patient {string}") do |tenant, patient|
  @eligibility_dashboard_demo_error = nil
  begin
    @eligibility_dashboard_demo_result =
      Corvid::EligibilityDashboardService.demo_eligibility_check(
        tenant: tenant,
        patient_identifier: patient
      )
  rescue Corvid::EligibilityDashboardService::NonSyntheticPatientError => e
    @eligibility_dashboard_demo_error = e
  end
end

When("I query eligibility EDI dashboard recent checks for tenant {string} with limit {int}") do |tenant, limit|
  @eligibility_dashboard_recent_checks =
    Corvid::EligibilityDashboardService.recent_eligibility_checks(tenant: tenant, limit: limit)
end

Then("the eligibility EDI dashboard adapter status should be {string}") do |expected|
  assert_equal expected, @eligibility_dashboard_adapter_status[:status]
end

Then("the eligibility EDI dashboard adapter status should not be {string}") do |forbidden|
  refute_equal forbidden, @eligibility_dashboard_adapter_status[:status]
end

Then("the eligibility EDI dashboard adapter class should be {string}") do |expected|
  assert_equal expected, @eligibility_dashboard_adapter_status[:adapter_class]
end

Then("the eligibility EDI dashboard demo outcome should be {string}") do |expected|
  assert_equal expected, @eligibility_dashboard_demo_result[:outcome]
end

Then("the eligibility EDI dashboard demo eligible flag should be true") do
  assert_equal true, @eligibility_dashboard_demo_result[:eligible]
end

Then("the eligibility EDI dashboard demo eligible flag should be unset") do
  assert_nil @eligibility_dashboard_demo_result[:eligible]
end

Then("the eligibility EDI dashboard demo error message should be {string}") do |expected|
  assert_equal expected, @eligibility_dashboard_demo_result[:error][:message]
end

Then("the eligibility EDI dashboard demo result should not expose raw PHI from the error") do
  refute_includes @eligibility_dashboard_demo_result.inspect, "TEST,PATIENT 001"
end

Then("the eligibility EDI dashboard demo check should be refused as non-synthetic") do
  assert_instance_of Corvid::EligibilityDashboardService::NonSyntheticPatientError,
                     @eligibility_dashboard_demo_error
  assert_nil @eligibility_dashboard_demo_result
end

Then("the eligibility EDI dashboard recent checks should be unavailable") do
  assert_equal false, @eligibility_dashboard_recent_checks[:available]
end

Then("the eligibility EDI dashboard recent checks reason should be {string}") do |expected|
  assert_equal expected, @eligibility_dashboard_recent_checks[:reason]
end

Then("the eligibility EDI dashboard recent checks list should be empty") do
  assert_equal [], @eligibility_dashboard_recent_checks[:checks]
end

After do
  next unless instance_variable_defined?(:@saved_eligibility_dashboard_edi_adapter)

  Corvid.configuration.edi_adapter = @saved_eligibility_dashboard_edi_adapter
  Corvid.configuration.phi_sanitizer = @saved_eligibility_dashboard_phi_sanitizer
end
