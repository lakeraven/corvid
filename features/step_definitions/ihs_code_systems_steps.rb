# frozen_string_literal: true

IHS_ELIGIBILITY_SYSTEM_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-service-eligibility"
IHS_BENEFICIARY_SYSTEM_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-beneficiary-classification"

When("I look up IHS eligibility code {string}") do |code|
  @ihs_lookup = Corvid::Terminology::IhsCodeSystems.lookup(IHS_ELIGIBILITY_SYSTEM_URL, code)
end

When("I look up IHS eligibility code with no code") do
  @ihs_lookup = Corvid::Terminology::IhsCodeSystems.lookup(IHS_ELIGIBILITY_SYSTEM_URL, nil)
end

When("I look up IHS beneficiary code {string}") do |code|
  @ihs_lookup = Corvid::Terminology::IhsCodeSystems.lookup(IHS_BENEFICIARY_SYSTEM_URL, code)
end

Then("the IHS code is found with display {string}") do |display|
  assert @ihs_lookup.found?, "expected the IHS code to be found"
  assert_equal display, @ihs_lookup.display
  assert_nil @ihs_lookup.reason
  assert_equal :found, @ihs_lookup.determination
end

Then("the IHS code is not found") do
  refute @ihs_lookup.found?, "expected the IHS code not to be found"
end

Then("the IHS lookup could not determine the code because it is {string}") do |reason|
  assert_equal reason.to_sym, @ihs_lookup.reason
  assert_equal :could_not_determine, @ihs_lookup.determination
end

Then("the IHS lookup has no display") do
  assert_nil @ihs_lookup.display
end

Given("a terminology registry with the IHS code systems registered") do
  @ihs_registry = Corvid::Terminology::IhsCodeSystems.register(Corvid::Terminology::Registry.new)
end

When("I expand a ValueSet that includes the whole IHS beneficiary system") do
  value_set = {
    "resourceType" => "ValueSet",
    "compose" => { "include" => [ { "system" => IHS_BENEFICIARY_SYSTEM_URL } ] }
  }
  expander = Corvid::Terminology::Expander.new(registry: @ihs_registry)
  @ihs_expansion = expander.expand(value_set)
end

Then("the IHS expansion total is {int}") do |total|
  expansion = @ihs_expansion.fetch("expansion")
  assert_equal total, expansion.fetch("total")
  assert_equal total, expansion.fetch("contains").size
end

Then("the IHS expansion contains beneficiary code {string} with display {string}") do |code, display|
  entry = @ihs_expansion.fetch("expansion").fetch("contains").find do |c|
    c["system"] == IHS_BENEFICIARY_SYSTEM_URL && c["code"] == code
  end
  refute_nil entry, "expected #{code} in the IHS expansion"
  assert_equal display, entry["display"]
end

When("I expand the whole IHS eligibility system with activeOnly") do
  value_set = {
    "resourceType" => "ValueSet",
    "compose" => { "include" => [ { "system" => IHS_ELIGIBILITY_SYSTEM_URL } ] }
  }
  expander = Corvid::Terminology::Expander.new(registry: @ihs_registry)
  @ihs_expansion = nil
  @ihs_expansion_error = nil
  begin
    @ihs_expansion = expander.expand(value_set, active_only: true)
  rescue Corvid::Terminology::ExpansionError => e
    @ihs_expansion_error = e
  end
end

Then("the IHS expansion fails because concept status is unknown") do
  assert_nil @ihs_expansion, "expected no IHS expansion when concept status is unknown"
  refute_nil @ihs_expansion_error, "expected an ExpansionError"
  assert_equal :concept_status_unknown, @ihs_expansion_error.reason
end
