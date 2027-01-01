# frozen_string_literal: true

require "date"
require "corvid"
require "corvid/claims/adapters/fixture"
require "corvid/adapters/unsupported_operation"
require "money"
require "yaml"

SHIPPED_FIXTURES_DIR = File.expand_path("../../lib/corvid/claims/fixtures", __dir__)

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
  refute_nil claim.claim_control_token
  assert_match token, claim.claim_control_token
  rendering = claim.lines.first.rendering_clinician_token
  refute_nil rendering
  assert_match token, rendering
  diagnosis = claim.diagnosis_token
  refute_nil diagnosis
  assert_match token, diagnosis
end

Then("no field holds a name date of birth member number or diagnosis code") do
  claim = @inbound_claims.first
  identifying = shipped_fixture_identifying_values
  assert_predicate identifying, :any?, "shipped fixture YAML must declare identifying values to guard against"
  strings, visited_token = collect_inbound_strings(claim)
  refute_nil visited_token, "PHI walker must reach claim_control_token on the normalized claim"
  blob = strings.join("\n")
  identifying.each do |fragment|
    refute_includes blob, fragment, "normalized claim must not carry fixture identifying data"
  end
  refute_match(/\A\d{4}-\d{2}-\d{2}\z/, blob, "normalized claim must not expose bare date-of-birth literals")
end

Then('the claim patient is "unmatched"') do
  assert_equal :unmatched, @inbound_claims.first.patient_token
end

Then('UnsupportedOperation is raised for operation {string}') do |operation|
  assert_kind_of Corvid::Adapters::UnsupportedOperation, @inbound_error
  assert_equal operation.to_sym, @inbound_error.operation
  assert_equal :claims_intake, @inbound_error.port
end

def shipped_fixture_identifying_values
  values = []
  Dir.glob(File.join(SHIPPED_FIXTURES_DIR, "*.yml")).sort.each do |path|
    doc = YAML.safe_load_file(path, permitted_classes: [ Date ])
    values.concat(identifying_values_from_fixture_doc(doc))
  end
  values.uniq
end

def identifying_values_from_fixture_doc(doc)
  return [] unless doc.is_a?(Hash)

  values = []
  patient = doc["patient"]
  if patient.is_a?(Hash)
    %w[name date_of_birth member_id].each do |key|
      values << patient[key] if patient[key].is_a?(String) && !patient[key].empty?
    end
  end

  subscriber = doc["subscriber"]
  if subscriber.is_a?(Hash)
    %w[name date_of_birth member_id].each do |key|
      values << subscriber[key] if subscriber[key].is_a?(String) && !subscriber[key].empty?
    end
  end

  values << doc["control_number"] if doc["control_number"].is_a?(String) && !doc["control_number"].empty?

  Array(doc["diagnosis_codes"]).each do |code|
    values << code if code.is_a?(String) && !code.empty?
  end

  Array(doc["other_payers"]).each do |payer|
    next unless payer.is_a?(Hash)

    name = payer["name"]
    values << name if name.is_a?(String) && !name.empty?
  end

  Array(doc["lines"]).each do |line|
    next unless line.is_a?(Hash)

    npi = line["rendering_npi"]
    values << npi if npi.is_a?(String) && !npi.empty?
  end

  values
end

# Returns [collected strings, claim_control_token if visited]
def collect_inbound_strings(value, out = [], visited_control_token = nil)
  case value
  when String
    out << value
  when Symbol
    out << value.to_s unless value == :unmatched
  when Array
    value.each do |element|
      out, visited_control_token = collect_inbound_strings(element, out, visited_control_token)
    end
  when Hash
    value.each_value do |element|
      out, visited_control_token = collect_inbound_strings(element, out, visited_control_token)
    end
  when Integer, Float, TrueClass, FalseClass, NilClass, Date, Time, DateTime
    # structured scalars; fixture DOB literals must not appear as bare strings on claims
  when Money
    out, visited_control_token = collect_inbound_strings(value.cents, out, visited_control_token)
    out, visited_control_token = collect_inbound_strings(value.currency.to_s, out, visited_control_token)
  else
    if value.respond_to?(:to_h) && !value.is_a?(Exception)
      if value.respond_to?(:claim_control_token)
        token = value.claim_control_token
        visited_control_token = token if token.is_a?(String)
      end
      out, visited_control_token = collect_inbound_strings(value.to_h, out, visited_control_token)
    else
      flunk("collect_inbound_strings cannot walk #{value.class}")
    end
  end
  [ out, visited_control_token ]
end
