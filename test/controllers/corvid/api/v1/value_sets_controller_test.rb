# frozen_string_literal: true

require "test_helper"

class Corvid::Api::V1::ValueSetsControllerTest < ActionDispatch::IntegrationTest
  TENANT = "tenant_terminology_test"
  FIXTURES = File.expand_path("../../../../fixtures/terminology", __dir__)
  EXPAND_PATH = "/corvid/api/v1/ValueSet/$expand"
  SNOMED_URL = "http://snomed.info/sct"
  LOINC_URL = "http://loinc.org"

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

  def headers
    { "X-Tenant-Identifier" => TENANT, "Content-Type" => "application/json" }
  end

  def expand_parameters(**params)
    body = { "resourceType" => "Parameters", "parameter" => [] }
    params.each do |name, value|
      case name
      when :valueSet
        body["parameter"] << { "name" => "valueSet", "resource" => value }
      when :url
        body["parameter"] << { "name" => "url", "valueUri" => value }
      when :filter
        body["parameter"] << { "name" => "filter", "valueString" => value }
      when :count
        body["parameter"] << { "name" => "count", "valueInteger" => value }
      when :offset
        body["parameter"] << { "name" => "offset", "valueInteger" => value }
      when :activeOnly
        body["parameter"] << { "name" => "activeOnly", "valueBoolean" => value }
      when :includeDesignations
        body["parameter"] << { "name" => "includeDesignations", "valueBoolean" => value }
      end
    end
    body.to_json
  end

  test "expand returns 200 ValueSet for implicit SNOMED url" do
    post EXPAND_PATH,
         params: expand_parameters(url: "#{SNOMED_URL}?fhir_vs=isa/73211009"),
         headers: headers

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal "ValueSet", body["resourceType"]
    codes = body.dig("expansion", "contains").map { |c| c["code"] }
    assert_includes codes, "44054006"
  end

  test "expand returns 400 for body that is not Parameters" do
    post EXPAND_PATH, params: { "resourceType" => "ValueSet" }.to_json, headers: headers

    assert_response :bad_request
    outcome = JSON.parse(response.body)
    assert_equal "OperationOutcome", outcome["resourceType"]
  end

  test "expand returns 400 when neither valueSet nor url given" do
    post EXPAND_PATH, params: expand_parameters(filter: "x"), headers: headers

    assert_response :bad_request
    outcome = JSON.parse(response.body)
    assert_equal "OperationOutcome", outcome["resourceType"]
  end

  test "expand returns 400 for parameter wrong type" do
    payload = {
      "resourceType" => "Parameters",
      "parameter" => [ { "name" => "url", "valueString" => "http://example.org" } ]
    }
    post EXPAND_PATH, params: payload.to_json, headers: headers

    assert_response :bad_request
    assert_equal "OperationOutcome", JSON.parse(response.body)["resourceType"]
  end

  test "expand returns 400 for negative count" do
    vs = loinc_value_set(%w[4548-4])
    post EXPAND_PATH, params: expand_parameters(valueSet: vs, count: -1), headers: headers

    assert_response :bad_request
    issue = JSON.parse(response.body).fetch("issue").first
    assert_equal "invalid", issue["code"]
    assert_equal "invalid_parameter", issue["diagnostics"]
  end

  test "expand returns 422 OperationOutcome for unknown code system" do
    vs = {
      "resourceType" => "ValueSet",
      "compose" => {
        "include" => [ { "system" => "http://example.org/fhir/CodeSystem/not-registered", "concept" => [ { "code" => "X" } ] } ]
      }
    }
    post EXPAND_PATH, params: expand_parameters(valueSet: vs), headers: headers

    assert_response :unprocessable_entity
    outcome = JSON.parse(response.body)
    assert_equal "OperationOutcome", outcome["resourceType"]
    issue = outcome.fetch("issue").first
    assert_equal "not-found", issue["code"]
    assert_equal "unknown_code_system", issue["diagnostics"]
    refute outcome.key?("expansion")
  end

  test "expand without X-Tenant-Identifier header proceeds under the authenticated principal's tenant" do
    Corvid::TenantContext.reset!

    post EXPAND_PATH,
         params: expand_parameters(url: "#{SNOMED_URL}?fhir_vs=isa/73211009"),
         headers: { "Content-Type" => "application/json" }

    assert_response :success
    assert_equal "ValueSet", JSON.parse(response.body)["resourceType"]
  end

  test "expand is refused with 401 when no authenticator is configured" do
    Corvid.configuration.api_authenticator = nil

    post EXPAND_PATH,
         params: expand_parameters(url: "#{SNOMED_URL}?fhir_vs=isa/73211009"),
         headers: headers

    assert_response :unauthorized
    refute JSON.parse(response.body).key?("expansion")
  end

  test "expand returns 422 OperationOutcome for incomplete code system on whole-system include" do
    version = "2.77-fragment-controller-spec"
    registry = Corvid::Terminology::Registry.new
    registry.register(load_code_system("snomed_fixture.json"))
    registry.register(
      Corvid::Terminology::CodeSystem.from_fhir(
        "url" => LOINC_URL,
        "version" => version,
        "content" => "fragment",
        "hierarchyMeaning" => "is-a",
        "concept" => [
          {
            "code" => "4548-4",
            "display" => "Hemoglobin A1c/Hemoglobin.total in Blood",
            "property" => [ { "code" => "status", "valueCode" => "active" } ]
          }
        ]
      )
    )
    Corvid.configure { |c| c.terminology_registry = registry }

    vs = {
      "resourceType" => "ValueSet",
      "compose" => {
        "include" => [ { "system" => LOINC_URL, "version" => version } ]
      }
    }
    post EXPAND_PATH, params: expand_parameters(valueSet: vs), headers: headers

    assert_response :unprocessable_entity
    outcome = JSON.parse(response.body)
    assert_equal "OperationOutcome", outcome["resourceType"]
    issue = outcome.fetch("issue").first
    assert_equal "incomplete", issue["code"]
    assert_equal "incomplete_code_system", issue["diagnostics"]
    refute outcome.key?("expansion")
  end

  private

  def load_code_system(filename)
    Corvid::Terminology::CodeSystem.from_fhir(
      JSON.parse(File.read(File.join(FIXTURES, filename)))
    )
  end

  def loinc_value_set(codes)
    {
      "resourceType" => "ValueSet",
      "compose" => {
        "include" => [
          {
            "system" => LOINC_URL,
            "version" => "2.77",
            "concept" => codes.map { |c| { "code" => c } }
          }
        ]
      }
    }
  end
end
