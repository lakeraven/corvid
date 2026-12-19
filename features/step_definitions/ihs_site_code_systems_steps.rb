# frozen_string_literal: true

IHS_SITE_SERVICE_UNIT_SYSTEM_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-service-unit"
IHS_SITE_COMMUNITY_SYSTEM_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-community"
IHS_SITE_FIXTURES = File.expand_path("../../test/fixtures/terminology/ihs_site_code_systems", __dir__)

IHS_SITE_TABLE_DEFECTS = {
  "no concepts" => ->(r) { r["concept"] = [] },
  "a duplicate code" => ->(r) { r["concept"] << { "code" => "EX01", "display" => "Example Service Unit Again" } },
  "a blank display" => ->(r) { r["concept"][0]["display"] = " " },
  "an unknown url" => ->(r) { r["url"] = "https://lakeraven.com/fhir/CodeSystem/unknown" },
  "content not-present" => ->(r) { r["content"] = "not-present" },
  "a nested concept" => ->(r) { r["concept"][0]["concept"] = [ { "code" => "EX03", "display" => "Example Nested" } ] },
  "no version" => ->(r) { r.delete("version") }
}.freeze

def ihs_site_fixture(filename)
  JSON.parse(File.read(File.join(IHS_SITE_FIXTURES, filename)))
end

When("I look up shipped IHS service unit code {string}") do |code|
  @ihs_site_lookup = Corvid::Terminology::IhsSiteCodeSystems.lookup(IHS_SITE_SERVICE_UNIT_SYSTEM_URL, code)
end

Given("a terminology registry with the shipped IHS site code systems registered") do
  @ihs_site_registry = Corvid::Terminology::IhsSiteCodeSystems.register(Corvid::Terminology::Registry.new)
end

When("I expand a ValueSet that includes the whole shipped IHS community system") do
  value_set = {
    "resourceType" => "ValueSet",
    "compose" => { "include" => [ { "system" => IHS_SITE_COMMUNITY_SYSTEM_URL } ] }
  }
  expander = Corvid::Terminology::Expander.new(registry: @ihs_site_registry)
  @ihs_site_expansion = nil
  @ihs_site_expansion_error = nil
  begin
    @ihs_site_expansion = expander.expand(value_set)
  rescue Corvid::Terminology::ExpansionError => e
    @ihs_site_expansion_error = e
  end
end

Then("the IHS site expansion fails because the code system is incomplete") do
  assert_nil @ihs_site_expansion, "expected no expansion of a system with no codes"
  refute_nil @ihs_site_expansion_error, "expected an ExpansionError"
  assert_equal :incomplete_code_system, @ihs_site_expansion_error.reason
end

Given("the synthetic IHS site table {string} is loaded") do |filename|
  @ihs_site_table = Corvid::Terminology::IhsSiteCodeSystems.site_table(ihs_site_fixture(filename))
end

When("I look up IHS site table code {string}") do |code|
  @ihs_site_lookup = @ihs_site_table.lookup(code)
end

When("I look up IHS site table code with no code") do
  @ihs_site_lookup = @ihs_site_table.lookup(nil)
end

When("I load the synthetic IHS site table {string} with {}") do |filename, defect|
  resource = ihs_site_fixture(filename)
  IHS_SITE_TABLE_DEFECTS.fetch(defect).call(resource)
  @ihs_site_table = nil
  @ihs_site_table_error = nil
  begin
    @ihs_site_table = Corvid::Terminology::IhsSiteCodeSystems.site_table(resource)
  rescue ArgumentError => e
    @ihs_site_table_error = e
  end
end

Then("the IHS site table is refused") do
  assert_nil @ihs_site_table, "expected no site table"
  refute_nil @ihs_site_table_error, "expected an ArgumentError"
end

Then("the IHS site code is found with display {string}") do |display|
  assert @ihs_site_lookup.found?, "expected the IHS site code to be found"
  assert_equal display, @ihs_site_lookup.display
  assert_nil @ihs_site_lookup.reason
  assert_equal :found, @ihs_site_lookup.determination
end

Then("the IHS site code is not found") do
  refute @ihs_site_lookup.found?, "expected the IHS site code not to be found"
end

Then("the IHS site lookup could not determine the code because it is {string}") do |reason|
  assert_equal reason.to_sym, @ihs_site_lookup.reason
  assert_equal :could_not_determine, @ihs_site_lookup.determination
end

Then("the IHS site lookup has no display") do
  assert_nil @ihs_site_lookup.display
end
