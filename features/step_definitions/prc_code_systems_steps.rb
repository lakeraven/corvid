# frozen_string_literal: true

PRC_AUTHORIZATION_STATUS_SYSTEM_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-chs-approval-status"
PRC_MEDICAL_PRIORITY_SYSTEM_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-prc-medical-priority"

When("I look up PRC authorization status code {string}") do |code|
  @prc_lookup = Corvid::Terminology::PrcCodeSystems.lookup(PRC_AUTHORIZATION_STATUS_SYSTEM_URL, code)
end

When("I look up PRC authorization status code with no code") do
  @prc_lookup = Corvid::Terminology::PrcCodeSystems.lookup(PRC_AUTHORIZATION_STATUS_SYSTEM_URL, nil)
end

When("I look up PRC medical priority code {string}") do |code|
  @prc_lookup = Corvid::Terminology::PrcCodeSystems.lookup(PRC_MEDICAL_PRIORITY_SYSTEM_URL, code)
end

Then("the PRC code is found with display {string}") do |display|
  assert @prc_lookup.found?, "expected the PRC code to be found"
  assert_equal display, @prc_lookup.display
  assert_nil @prc_lookup.reason
  assert_equal :found, @prc_lookup.determination
end

Then("the PRC code is not found") do
  refute @prc_lookup.found?, "expected the PRC code not to be found"
end

Then("the PRC lookup could not determine the code because it is {string}") do |reason|
  assert_equal reason.to_sym, @prc_lookup.reason
  assert_equal :could_not_determine, @prc_lookup.determination
end

Then("the PRC lookup has no display") do
  assert_nil @prc_lookup.display
end

Given("a terminology registry with the PRC code systems registered") do
  @prc_registry = Corvid::Terminology::PrcCodeSystems.register(Corvid::Terminology::Registry.new)
end

When("I expand a ValueSet that includes the whole PRC medical priority system") do
  value_set = {
    "resourceType" => "ValueSet",
    "compose" => { "include" => [ { "system" => PRC_MEDICAL_PRIORITY_SYSTEM_URL } ] }
  }
  expander = Corvid::Terminology::Expander.new(registry: @prc_registry)
  @prc_expansion = expander.expand(value_set)
end

Then("the PRC expansion total is {int}") do |total|
  expansion = @prc_expansion.fetch("expansion")
  assert_equal total, expansion.fetch("total")
  assert_equal total, expansion.fetch("contains").size
end

Then("the PRC expansion contains medical priority code {string} with display {string}") do |code, display|
  entry = @prc_expansion.fetch("expansion").fetch("contains").find do |c|
    c["system"] == PRC_MEDICAL_PRIORITY_SYSTEM_URL && c["code"] == code
  end
  refute_nil entry, "expected #{code} in the PRC expansion"
  assert_equal display, entry["display"]
end

When("I expand the whole PRC authorization status system with activeOnly") do
  value_set = {
    "resourceType" => "ValueSet",
    "compose" => { "include" => [ { "system" => PRC_AUTHORIZATION_STATUS_SYSTEM_URL } ] }
  }
  expander = Corvid::Terminology::Expander.new(registry: @prc_registry)
  @prc_expansion = nil
  @prc_expansion_error = nil
  begin
    @prc_expansion = expander.expand(value_set, active_only: true)
  rescue Corvid::Terminology::ExpansionError => e
    @prc_expansion_error = e
  end
end

Then("the PRC expansion fails because concept status is unknown") do
  assert_nil @prc_expansion, "expected no PRC expansion when concept status is unknown"
  refute_nil @prc_expansion_error, "expected an ExpansionError"
  assert_equal :concept_status_unknown, @prc_expansion_error.reason
end
