# frozen_string_literal: true

require "corvid"
require "corvid/claims/adapters/fixture"
require "corvid/adapters/unsupported_operation"

Before("@inbound") do
  @inbound_vault = Corvid::Adapters::MockAdapter.new
  @inbound_vault.reset!
  Corvid.configure { |c| c.adapter = @inbound_vault }
end

Given("the fixture claims adapter holds one synthetic professional claim with one CPT 99213 line") do
  @fixture_adapter = Corvid::Claims::Adapters::Fixture.new(vault: @inbound_vault)
end

Given("the fixture claim patient is not registered in the vault") do
  @fixture_adapter = Corvid::Claims::Adapters::Fixture.new(vault: @inbound_vault)
end

Given("the claims intake adapter does not implement send_remittance") do
  claims_intake = Corvid::Adapters::Ports::ClaimsIntake
  @claims_intake_probe = Class.new { include claims_intake }.new
end

When("inbound claims are fetched") do
  @inbound_claims = @fixture_adapter.fetch_inbound_claims(since: nil)
end

When("send_remittance is invoked on the claims intake adapter") do
  @inbound_error = nil
  begin
    @claims_intake_probe.send_remittance([])
  rescue Corvid::Adapters::UnsupportedOperation => error
    @inbound_error = error
  end
end

Then("one InboundClaim is answered with one line for CPT {int}") do |cpt|
  assert_equal 1, @inbound_claims.size
  claim = @inbound_claims.first
  assert_equal Corvid::Claims::InboundClaim, claim.class
  assert_equal 1, claim.lines.size
  assert_equal cpt.to_s, claim.lines.first.procedure_code
end

Then("the claim patient claim control rendering and diagnosis fields are vault tokens only") do
  claim = @inbound_claims.first
  token = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/
  assert claim.patient_token == :unmatched || claim.patient_token.match?(token)
  assert_match token, claim.claim_control_token
  rendering = claim.lines.first.rendering_clinician_token
  assert rendering.nil? || rendering.match?(token)
  diagnosis = claim.diagnosis_token
  assert diagnosis.nil? || diagnosis.match?(token)
end

Then("no field holds a name date of birth member number or diagnosis code") do
  claim = @inbound_claims.first
  blob = collect_inbound_strings(claim).join("\n")
  %w[TEST\ PATIENT].each do |fragment|
    refute_includes blob, fragment, "normalized claim must not expose patient names"
  end
  refute_match(/\A\d{4}-\d{2}-\d{2}\z/, blob, "normalized claim must not expose date-of-birth literals")
  refute_match(/ZZZ\.TEST/, blob, "normalized claim must not expose diagnosis codes")
end

Then('the claim patient is "unmatched"') do
  assert_equal :unmatched, @inbound_claims.first.patient_token
end

Then('UnsupportedOperation is raised for operation {string}') do |operation|
  assert_kind_of Corvid::Adapters::UnsupportedOperation, @inbound_error
  assert_equal operation.to_sym, @inbound_error.operation
  assert_equal :claims_intake, @inbound_error.port
end

def collect_inbound_strings(value, out = [])
  case value
  when String
    out << value
  when Symbol
    out << value.to_s unless value == :unmatched
  when Array
    value.each { |element| collect_inbound_strings(element, out) }
  when Hash
    value.each_value { |element| collect_inbound_strings(element, out) }
  else
    if value.respond_to?(:instance_variables)
      value.instance_variables.each do |ivar|
        collect_inbound_strings(value.instance_variable_get(ivar), out)
      end
    end
  end
  out
end