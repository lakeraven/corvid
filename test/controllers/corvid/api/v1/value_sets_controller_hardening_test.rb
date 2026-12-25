# frozen_string_literal: true

require "test_helper"

class Corvid::Api::V1::ValueSetsControllerHardeningTest < ActionDispatch::IntegrationTest
  TENANT = "tenant_terminology_hardening"
  FIXTURES = File.expand_path("../../../../fixtures/terminology", __dir__)
  EXPAND_PATH = "/corvid/api/v1/ValueSet/$expand"
  SNOMED_URL = "http://snomed.info/sct"

  setup do
    Corvid::TenantContext.reset!
    @original_registry = Corvid.configuration.terminology_registry
    registry = Corvid::Terminology::Registry.new
    registry.register(load_code_system("snomed_fixture.json"))
    registry.register(load_code_system("loinc_fixture.json"))
    Corvid.configure { |c| c.terminology_registry = registry }
    Corvid::TenantContext.current_tenant_identifier = TENANT
    principal = Struct.new(:tenant_identifier).new(TENANT)
    Corvid.configuration.api_authenticator = ->(_request) { principal }
  end

  teardown do
    Corvid.configuration.api_authenticator = nil
    Corvid.configure { |c| c.terminology_registry = @original_registry }
    Corvid::TenantContext.reset!
  end

  test "query string parameters on expand are rejected and never silently applied" do
    url = "#{SNOMED_URL}?fhir_vs=isa/73211009"
    body = parameters_json("name" => "url", "valueUri" => url)

    post "#{EXPAND_PATH}?activeOnly=true", params: body, headers: headers
    assert_invalid_parameter("activeOnly")

    post "#{EXPAND_PATH}?exclude-system=http://example.org/fhir/CodeSystem/unused",
         params: body, headers: headers
    assert_invalid_parameter("exclude-system")

    post "#{EXPAND_PATH}?count=1", params: body, headers: headers
    assert_invalid_parameter("count")
  end

  test "unsupported parameter names are rejected and never dropped" do
    url = "#{SNOMED_URL}?fhir_vs=isa/73211009"
    %w[system-version exclude-system activeonly].each do |name|
      post EXPAND_PATH, params: parameters_json(
        { "name" => "url", "valueUri" => url },
        { "name" => name, "valueString" => "extra" }
      ), headers: headers
      assert_invalid_parameter(name)
    end

    post EXPAND_PATH, params: parameters_json(
      { "name" => "url", "valueUri" => url },
      { "name" => 12, "valueString" => "extra" }
    ), headers: headers
    assert_invalid_parameter("name")
  end

  test "a supported parameter given twice is rejected" do
    url = "#{SNOMED_URL}?fhir_vs=isa/73211009"
    post EXPAND_PATH, params: parameters_json(
      { "name" => "url", "valueUri" => url },
      { "name" => "url", "valueUri" => url }
    ), headers: headers

    assert_invalid_parameter("url")
  end

  test "valueSet and url together are rejected" do
    post EXPAND_PATH, params: parameters_json(
      { "name" => "valueSet", "resource" => loinc_value_set },
      { "name" => "url", "valueUri" => "#{SNOMED_URL}?fhir_vs=isa/73211009" }
    ), headers: headers

    assert_invalid_parameter("valueSet")
    assert_includes JSON.parse(response.body).dig("issue", 0, "details", "text"), "url"
  end

  test "a parameter with more than one value carrier is rejected" do
    post EXPAND_PATH, params: parameters_json(
      "name" => "url",
      "valueUri" => "#{SNOMED_URL}?fhir_vs=isa/73211009",
      "valueDate" => "2020-01-01"
    ), headers: headers

    assert_invalid_parameter("url")
  end

  test "a body that is not valid UTF-8 is an OperationOutcome" do
    raw = {
      "resourceType" => "Parameters",
      "note" => "PLACEHOLDER",
      "parameter" => [
        { "name" => "url", "valueUri" => "#{SNOMED_URL}?fhir_vs=isa/73211009" }
      ]
    }.to_json.b
    raw.sub!("PLACEHOLDER", "\xFF".b)

    post EXPAND_PATH, params: raw, headers: headers

    assert_invalid_parameter("body")
  end

  test "a nil terminology registry is unknown_code_system and never a 500" do
    Corvid.configure { |c| c.terminology_registry = nil }
    post EXPAND_PATH, params: parameters_json(
      "name" => "url",
      "valueUri" => "#{SNOMED_URL}?fhir_vs=isa/73211009"
    ), headers: headers

    assert_response :unprocessable_entity
    outcome = JSON.parse(response.body)
    assert_equal "OperationOutcome", outcome["resourceType"]
    issue = outcome.fetch("issue").first
    assert_equal "unknown_code_system", issue["diagnostics"]
    assert_includes issue.dig("details", "text"), "no terminology registry configured"
    refute outcome.key?("expansion")
  end

  private

  def headers
    { "X-Tenant-Identifier" => TENANT, "Content-Type" => "application/json" }
  end

  def parameters_json(*parts)
    list = parts.flatten
    { "resourceType" => "Parameters", "parameter" => list }.to_json
  end

  def assert_invalid_parameter(parameter_name)
    assert_response :bad_request
    outcome = JSON.parse(response.body)
    assert_equal "OperationOutcome", outcome["resourceType"]
    issue = outcome.fetch("issue").first
    assert_equal "invalid", issue["code"]
    assert_equal "invalid_parameter", issue["diagnostics"]
    assert_includes issue.dig("details", "text"), parameter_name
    refute outcome.key?("expansion")
  end

  def load_code_system(filename)
    Corvid::Terminology::CodeSystem.from_fhir(
      JSON.parse(File.read(File.join(FIXTURES, filename)))
    )
  end

  def loinc_value_set
    {
      "resourceType" => "ValueSet",
      "compose" => {
        "include" => [
          {
            "system" => "http://loinc.org",
            "version" => "2.77",
            "concept" => [ { "code" => "4548-4" } ]
          }
        ]
      }
    }
  end
end
