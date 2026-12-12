# frozen_string_literal: true

require "test_helper"

class Corvid::Api::V1::ConceptMapTranslateControllerTest < ActionDispatch::IntegrationTest
  TENANT = "tnt_434_api"

  LOCAL_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-local"
  STD_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-standard"
  MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-api"
  TRANSLATE_PATH = "/corvid/api/v1/fhir/ConceptMap/$translate"

  setup do
    Corvid::TenantContext.reset!
    Corvid::TenantContext.current_tenant_identifier = TENANT
    Corvid::ConceptMapElement.unscoped.delete_all if Corvid.const_defined?(:ConceptMapElement, false)
    Corvid::ConceptMap.unscoped.delete_all if Corvid.const_defined?(:ConceptMap, false)
  end

  teardown do
    Corvid::TenantContext.reset!
  end

  def headers
    { "X-Tenant-Identifier" => TENANT, "Content-Type" => "application/fhir+json", "Accept" => "application/fhir+json" }
  end

  def seed_mapping
    map = Corvid::ConceptMap.create!(
      url: MAP_URL,
      status: "active",
      source_system: LOCAL_SYSTEM,
      target_system: STD_SYSTEM
    )
    Corvid::ConceptMapElement.create!(
      concept_map: map,
      source_code: "LOC-001",
      target_code: "STD-100",
      equivalence: "equivalent",
      target_display: "Standard hundred"
    )
    map
  end

  def parse_parameters
    assert_equal "application/fhir+json", response.media_type
    body = JSON.parse(response.body)
    assert_equal "Parameters", body["resourceType"]
    body
  end

  def parameter_named(body, name)
    body.fetch("parameter").find { |p| p["name"] == name }
  end

  def match_parts(body)
    body.fetch("parameter").select { |p| p["name"] == "match" }
  end

  test "GET translate returns FHIR Parameters for a successful forward mapping" do
    seed_mapping
    get TRANSLATE_PATH, params: { code: "LOC-001", system: LOCAL_SYSTEM }, headers: headers

    assert_response :success
    params = parse_parameters
    assert_equal true, parameter_named(params, "result")["valueBoolean"]
    assert_nil parameter_named(params, "message")
    matches = match_parts(params)
    assert_equal 1, matches.size
    parts = matches.first.fetch("part")
    assert_equal "equivalent", parts.find { |p| p["name"] == "equivalence" }["valueCode"]
    coding = parts.find { |p| p["name"] == "concept" }["valueCoding"]
    assert_equal STD_SYSTEM, coding["system"]
    assert_equal "STD-100", coding["code"]
    assert_equal "Standard hundred", coding["display"]
    assert_equal MAP_URL, parts.find { |p| p["name"] == "source" }["valueUri"]
  end

  test "GET translate returns result false and message for no_mapping" do
    seed_mapping
    get TRANSLATE_PATH, params: { code: "LOC-404", system: LOCAL_SYSTEM }, headers: headers

    assert_response :success
    params = parse_parameters
    assert_equal false, parameter_named(params, "result")["valueBoolean"]
    assert_predicate parameter_named(params, "message")["valueString"], :present?
    assert_empty match_parts(params)
  end

  test "GET translate returns 200 for unknown_system" do
    get TRANSLATE_PATH, params: { code: "LOC-001", system: LOCAL_SYSTEM }, headers: headers

    assert_response :success
    params = parse_parameters
    assert_equal false, parameter_named(params, "result")["valueBoolean"]
    assert_predicate parameter_named(params, "message")["valueString"], :present?
  end

  test "GET translate puts result parameter first" do
    seed_mapping
    get TRANSLATE_PATH, params: { code: "LOC-001", system: LOCAL_SYSTEM }, headers: headers

    params = parse_parameters
    assert_equal "result", params["parameter"].first["name"]
  end

  test "GET translate supports reverse true" do
    seed_mapping
    get TRANSLATE_PATH,
        params: { code: "STD-100", system: STD_SYSTEM, reverse: "true" },
        headers: headers

    assert_response :success
    params = parse_parameters
    assert_equal true, parameter_named(params, "result")["valueBoolean"]
    coding = match_parts(params).first.fetch("part").find { |p| p["name"] == "concept" }["valueCoding"]
    assert_equal LOCAL_SYSTEM, coding["system"]
    assert_equal "LOC-001", coding["code"]
  end

  test "GET translate omits display on concept when display is nil" do
    map = seed_mapping
    Corvid::ConceptMapElement.find_by!(concept_map: map, source_code: "LOC-001").update!(target_display: nil)

    get TRANSLATE_PATH, params: { code: "LOC-001", system: LOCAL_SYSTEM }, headers: headers

    params = parse_parameters
    coding = match_parts(params).first.fetch("part").find { |p| p["name"] == "concept" }["valueCoding"]
    refute coding.key?("display")
  end

  test "GET missing code returns 400 with Parameters body" do
    get TRANSLATE_PATH, params: { system: LOCAL_SYSTEM }, headers: headers

    assert_response :bad_request
    params = parse_parameters
    assert_equal false, parameter_named(params, "result")["valueBoolean"]
    assert_predicate parameter_named(params, "message")["valueString"], :present?
  end

  test "GET invalid reverse value returns 400" do
    get TRANSLATE_PATH,
        params: { code: "LOC-001", system: LOCAL_SYSTEM, reverse: "maybe" },
        headers: headers

    assert_response :bad_request
  end

  test "POST translate accepts FHIR Parameters body" do
    seed_mapping
    body = {
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "code", valueCode: "LOC-001" },
        { name: "reverse", valueBoolean: false }
      ]
    }

    post TRANSLATE_PATH, params: body.to_json, headers: headers

    assert_response :success
    params = parse_parameters
    assert_equal true, parameter_named(params, "result")["valueBoolean"]
  end

  test "POST translate passes targetsystem and url filters" do
    map = seed_mapping
    alt_url = "http://example.org/fhir/ConceptMap/synthetic-api-alt"
    Corvid::ConceptMap.create!(
      url: alt_url,
      status: "active",
      source_system: LOCAL_SYSTEM,
      target_system: STD_SYSTEM
    )
    Corvid::ConceptMapElement.create!(
      concept_map: Corvid::ConceptMap.find_by!(url: alt_url),
      source_code: "LOC-001",
      target_code: "STD-ALT",
      equivalence: "equal"
    )

    body = {
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "code", valueCode: "LOC-001" },
        { name: "url", valueUri: alt_url },
        { name: "targetsystem", valueUri: STD_SYSTEM }
      ]
    }
    post TRANSLATE_PATH, params: body.to_json, headers: headers

    assert_response :success
    coding = match_parts(parse_parameters).first.fetch("part").find { |p| p["name"] == "concept" }["valueCoding"]
    assert_equal "STD-ALT", coding["code"]
    assert_equal alt_url, Corvid::ConceptMap.find_by!(url: alt_url).url
    refute_equal map.url, alt_url
  end

  test "missing tenant header returns 400" do
    get TRANSLATE_PATH, params: { code: "LOC-001", system: LOCAL_SYSTEM }, headers: headers.except("X-Tenant-Identifier")

    assert_response :bad_request
  end
end
