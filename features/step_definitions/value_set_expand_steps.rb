# frozen_string_literal: true

FIXTURES = File.expand_path("../../test/fixtures/terminology", __dir__)
EXPAND_PATH = "/corvid/api/v1/ValueSet/$expand"
TENANT = "cucumber_terminology_tenant"
SNOMED_URL = "http://snomed.info/sct"
LOINC_URL = "http://loinc.org"
IHS_URL = "http://example.org/fhir/CodeSystem/ihs-local-fixture"
IHS_VERSION = "2026.1"

def terminology_registry
  @terminology_registry ||= begin
    registry = Corvid::Terminology::Registry.new
    registry.register(load_terminology_fixture("snomed_fixture.json"))
    registry.register(load_terminology_fixture("loinc_fixture.json"))
    registry
  end
end

def load_terminology_fixture(filename)
  Corvid::Terminology::CodeSystem.from_fhir(
    JSON.parse(File.read(File.join(FIXTURES, filename)))
  )
end

def build_ihs_code_system(count = 500)
  concepts = (1..count).map do |n|
    num = format("%04d", n)
    {
      "code" => "LOCAL-#{num}",
      "display" => "Fixture local concept #{num}",
      "property" => [ { "code" => "status", "valueCode" => "active" } ]
    }
  end
  Corvid::Terminology::CodeSystem.from_fhir(
    "url" => IHS_URL,
    "version" => IHS_VERSION,
    "content" => "complete",
    "hierarchyMeaning" => "is-a",
    "concept" => concepts
  )
end

def build_inactive_code_system
  Corvid::Terminology::CodeSystem.from_fhir(
    "url" => "http://example.org/fhir/CodeSystem/inactive-cucumber",
    "version" => "1.0",
    "content" => "complete",
    "hierarchyMeaning" => "is-a",
    "concept" => [
      { "code" => "ACTIVE-1", "display" => "Active concept", "property" => [ { "code" => "status", "valueCode" => "active" } ] },
      { "code" => "RETIRED-1", "display" => "Retired concept", "property" => [ { "code" => "status", "valueCode" => "retired" } ] }
    ]
  )
end

def expand_session
  @expand_session ||= ActionDispatch::Integration::Session.new(Rails.application)
end

# The JSON API authenticates every call (#604). The synthetic principal is set
# for this request only, so no other scenario inherits an authenticator.
def post_value_set_expand(parameters)
  Corvid.configure { |c| c.terminology_registry = terminology_registry }
  previous_authenticator = Corvid.configuration.api_authenticator
  principal = Struct.new(:tenant_identifier).new(TENANT)
  Corvid.configuration.api_authenticator = ->(_request) { principal }
  begin
    expand_session.post(
      EXPAND_PATH,
      params: parameters.to_json,
      headers: {
        "X-Tenant-Identifier" => TENANT,
        "Content-Type" => "application/json"
      }
    )
  ensure
    Corvid.configuration.api_authenticator = previous_authenticator
  end
  @expand_status = expand_session.response.status
  @expand_body = JSON.parse(expand_session.response.body)
rescue JSON::ParserError
  @expand_body = expand_session.response.body
end

def parameters_payload(**kwargs)
  payload = { "resourceType" => "Parameters", "parameter" => [] }
  kwargs.each do |name, value|
    case name
    when :valueSet
      payload["parameter"] << { "name" => "valueSet", "resource" => value }
    when :url
      payload["parameter"] << { "name" => "url", "valueUri" => value }
    when :filter
      payload["parameter"] << { "name" => "filter", "valueString" => value }
    when :count
      payload["parameter"] << { "name" => "count", "valueInteger" => value }
    when :offset
      payload["parameter"] << { "name" => "offset", "valueInteger" => value }
    when :activeOnly
      payload["parameter"] << { "name" => "activeOnly", "valueBoolean" => value }
    when :includeDesignations
      payload["parameter"] << { "name" => "includeDesignations", "valueBoolean" => value }
    end
  end
  payload
end

def reset_terminology_registry!
  return unless Corvid.const_defined?(:Terminology, false)

  Corvid.configure { |c| c.terminology_registry = Corvid::Terminology::Registry.new }
end

Before do
  @terminology_registry = nil
  @expand_session = nil
  @expand_parameters = nil
  @expand_body = nil
  @expand_status = nil
  @value_set = nil
  reset_terminology_registry!
end

After do
  reset_terminology_registry!
  @terminology_registry = nil
  @expand_session = nil
end

Given(/^a ValueSet for all descendants of SNOMED 73211009 \(Diabetes mellitus\)$/) do
  @value_set = nil
  @expand_parameters = parameters_payload(url: "#{SNOMED_URL}?fhir_vs=isa/73211009")
end

Given(/^a ValueSet that includes LOINC 4548-4$/) do
  code = "4548-4"
  @value_set = {
    "resourceType" => "ValueSet",
    "compose" => {
      "include" => [
        { "system" => LOINC_URL, "version" => "2.77", "concept" => [ { "code" => code } ] }
      ]
    }
  }
  @expand_parameters = parameters_payload(valueSet: @value_set)
end

Given("a local IHS ValueSet of {int} concepts") do |count|
  terminology_registry.register(build_ihs_code_system(count))
  @value_set = {
    "resourceType" => "ValueSet",
    "compose" => {
      "include" => [ { "system" => IHS_URL, "version" => IHS_VERSION } ]
    }
  }
  @expand_parameters = parameters_payload(valueSet: @value_set)
end

Given("a CodeSystem with an inactive concept") do
  terminology_registry.register(build_inactive_code_system)
  @value_set = {
    "resourceType" => "ValueSet",
    "compose" => {
      "include" => [
        {
          "system" => "http://example.org/fhir/CodeSystem/inactive-cucumber",
          "version" => "1.0"
        }
      ]
    }
  }
  @expand_parameters = parameters_payload(valueSet: @value_set)
end

Given("a ValueSet that includes a code system that is not loaded") do
  @value_set = {
    "resourceType" => "ValueSet",
    "compose" => {
      "include" => [
        {
          "system" => "http://example.org/fhir/CodeSystem/not-loaded-cucumber",
          "concept" => [ { "code" => "OFFLINE-1" } ]
        }
      ]
    }
  }
  @expand_parameters = parameters_payload(valueSet: @value_set)
end

Given("a ValueSet that includes SNOMED {int} with designations requested") do |code|
  @value_set = {
    "resourceType" => "ValueSet",
    "compose" => {
      "include" => [
        { "system" => SNOMED_URL, "concept" => [ { "code" => code.to_s } ] }
      ]
    }
  }
  @expand_parameters = parameters_payload(valueSet: @value_set, includeDesignations: true)
end

Given("a ValueSet that includes all LOINC fixture codes") do
  @value_set = {
    "resourceType" => "ValueSet",
    "compose" => {
      "include" => [ { "system" => LOINC_URL, "version" => "2.77" } ]
    }
  }
  @expand_parameters = parameters_payload(valueSet: @value_set)
end

When(/^I POST ValueSet\/\$expand$/) do
  post_value_set_expand(@expand_parameters)
end

When("I $expand with count={int} and offset={int}") do |count, offset|
  @expand_parameters = parameters_payload(valueSet: @value_set, count: count, offset: offset)
  post_value_set_expand(@expand_parameters)
end

When("I $expand with activeOnly=true") do
  @expand_parameters = parameters_payload(valueSet: @value_set, activeOnly: true)
  post_value_set_expand(@expand_parameters)
end

When(/^I \$expand with filter=Glucose$/) do
  @expand_parameters = parameters_payload(valueSet: @value_set, filter: "Glucose")
  post_value_set_expand(@expand_parameters)
end

Then(/^the expansion contains SNOMED 44054006 \(Type 2 diabetes\)$/) do
  code = "44054006"
  assert_equal 200, @expand_status
  contains = @expand_body.fetch("expansion").fetch("contains")
  match = contains.find { |c| c["system"] == SNOMED_URL && c["code"] == code.to_s }
  refute_nil match, "expected SNOMED #{code} in expansion"
end

Then("each concept carries system, code, and display") do
  @expand_body.fetch("expansion").fetch("contains").each do |concept|
    refute_nil concept["system"]
    refute_nil concept["code"]
    refute_nil concept["display"]
  end
end

Then("the expansion records the SNOMED CodeSystem version used") do
  params = @expand_body.fetch("expansion").fetch("parameter")
  used = params.find { |p| p["name"] == "used-codesystem" && p["valueUri"].start_with?(SNOMED_URL) }
  refute_nil used
  assert_match(/20250101/, used["valueUri"])
end

Then(/^the expansion contains LOINC 4548-4$/) do
  code = "4548-4"
  assert_equal 200, @expand_status
  contains = @expand_body.fetch("expansion").fetch("contains")
  match = contains.find { |c| c["system"] == LOINC_URL && c["code"] == code }
  refute_nil match
end

Then("the expansion records the LOINC CodeSystem version used") do
  params = @expand_body.fetch("expansion").fetch("parameter")
  used = params.find { |p| p["name"] == "used-codesystem" && p["valueUri"] == "#{LOINC_URL}|2.77" }
  refute_nil used
end

Then("exactly {int} concepts are returned and total is {int}") do |page_size, total|
  assert_equal 200, @expand_status
  expansion = @expand_body.fetch("expansion")
  assert_equal total, expansion["total"]
  assert_equal page_size, expansion["contains"].size
end

Then("the inactive concept is absent") do
  assert_equal 200, @expand_status
  codes = @expand_body.fetch("expansion").fetch("contains").map { |c| c["code"] }
  refute_includes codes, "RETIRED-1"
end

Then("the response is an OperationOutcome naming the unknown code system") do
  assert_equal 422, @expand_status
  assert_equal "OperationOutcome", @expand_body["resourceType"]
  diagnostics = @expand_body.fetch("issue").first.fetch("diagnostics")
  assert_equal "unknown_code_system", diagnostics
  text = @expand_body.fetch("issue").first.dig("details", "text").to_s
  assert_match(/not-loaded-cucumber|not loaded/i, text + diagnostics)
end

Then("no expansion is returned") do
  refute @expand_body.key?("expansion")
end

Then("the expansion concept includes a designation for Type II diabetes mellitus") do
  assert_equal 200, @expand_status
  entry = @expand_body.fetch("expansion").fetch("contains").first
  designations = entry.fetch("designation")
  assert designations.any? { |d| d["value"] == "Type II diabetes mellitus" }
end

Then(/^the expansion contains only LOINC 2345-7$/) do
  code = "2345-7"
  assert_equal 200, @expand_status
  contains = @expand_body.fetch("expansion").fetch("contains")
  assert_equal 1, contains.size
  assert_equal LOINC_URL, contains.first["system"]
  assert_equal code, contains.first["code"]
end
