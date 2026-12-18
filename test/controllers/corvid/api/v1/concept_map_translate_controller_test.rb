# frozen_string_literal: true

require "test_helper"

class Corvid::Api::V1::ConceptMapTranslateControllerTest < ActionDispatch::IntegrationTest
  TENANT = "tnt_434_api"

  LOCAL_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-local"
  STD_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-standard"
  OTHER_TARGET_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-other"
  MAP_URL = "http://example.org/fhir/ConceptMap/synthetic-api"
  TRANSLATE_PATH = "/corvid/api/v1/fhir/ConceptMap/$translate"

  UNSUPPORTED_FHIR_QUERY_PARAMS = %w[
    conceptMapVersion version source target coding codeableConcept dependency
  ].freeze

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

  def assert_refused_translate_request(expected_status: :bad_request)
    assert_response expected_status
    params = parse_parameters
    assert_equal false, parameter_named(params, "result")["valueBoolean"]
    assert_predicate parameter_named(params, "message")["valueString"], :present?
    assert_empty match_parts(params)
    params
  end

  def missing_input_message_via_get
    get TRANSLATE_PATH, params: { system: LOCAL_SYSTEM }, headers: headers
    parameter_named(parse_parameters, "message")["valueString"]
  end

  def post_translate_body(body)
    post TRANSLATE_PATH, params: body.to_json, headers: headers
  end

  def get_translate_raw_query(query_string)
    get "#{TRANSLATE_PATH}?#{query_string}", headers: headers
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
    seed_mapping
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
    matches = match_parts(parse_parameters)
    assert_equal 1, matches.size
    coding = matches.first.fetch("part").find { |p| p["name"] == "concept" }["valueCoding"]
    assert_equal "STD-ALT", coding["code"]
    assert_equal alt_url, matches.first.fetch("part").find { |p| p["name"] == "source" }["valueUri"]
  end

  test "POST translate targetsystem returns only the map into the requested target system" do
    seed_mapping
    other_url = "http://example.org/fhir/ConceptMap/synthetic-api-other-target"
    Corvid::ConceptMap.create!(
      url: other_url,
      status: "active",
      source_system: LOCAL_SYSTEM,
      target_system: OTHER_TARGET_SYSTEM
    )
    Corvid::ConceptMapElement.create!(
      concept_map: Corvid::ConceptMap.find_by!(url: other_url),
      source_code: "LOC-001",
      target_code: "OTH-001",
      equivalence: "equivalent",
      target_display: "Other system code"
    )

    body = {
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "code", valueCode: "LOC-001" },
        { name: "targetsystem", valueUri: OTHER_TARGET_SYSTEM }
      ]
    }
    post_translate_body(body)

    assert_response :success
    matches = match_parts(parse_parameters)
    assert_equal 1, matches.size
    coding = matches.first.fetch("part").find { |p| p["name"] == "concept" }["valueCoding"]
    assert_equal OTHER_TARGET_SYSTEM, coding["system"]
    assert_equal "OTH-001", coding["code"]
  end

  test "GET translate rejects duplicate code query values" do
    seed_mapping
    system_q = CGI.escape(LOCAL_SYSTEM)
    get_translate_raw_query("system=#{system_q}&code=Z&code=LOC-001")

    assert_refused_translate_request
  end

  test "POST translate rejects duplicate code parameters" do
    seed_mapping
    post_translate_body(
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "code", valueCode: "LOC-001" },
        { name: "code", valueCode: "LOC-002" }
      ]
    )

    assert_refused_translate_request
  end

  test "POST translate rejects duplicate system parameters" do
    seed_mapping
    post_translate_body(
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "system", valueUri: STD_SYSTEM },
        { name: "code", valueCode: "LOC-001" }
      ]
    )

    assert_refused_translate_request
  end

  test "POST translate rejects duplicate reverse parameters" do
    seed_mapping
    post_translate_body(
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "code", valueCode: "LOC-001" },
        { name: "reverse", valueBoolean: true },
        { name: "reverse", valueBoolean: false }
      ]
    )

    assert_refused_translate_request
  end

  UNSUPPORTED_FHIR_QUERY_PARAMS.each do |param_name|
    test "GET translate refuses unsupported FHIR parameter #{param_name}" do
      seed_mapping
      missing_msg = missing_input_message_via_get
      get TRANSLATE_PATH,
          params: { code: "LOC-001", system: LOCAL_SYSTEM, param_name => "http://example.org/fhir/synthetic" },
          headers: headers

      params = assert_refused_translate_request
      msg = parameter_named(params, "message")["valueString"]
      assert_not_equal missing_msg, msg
    end

    test "POST translate refuses unsupported FHIR parameter #{param_name}" do
      seed_mapping
      missing_msg = missing_input_message_via_get
      post_translate_body(
        resourceType: "Parameters",
        parameter: [
          { name: "system", valueUri: LOCAL_SYSTEM },
          { name: "code", valueCode: "LOC-001" },
          { name: param_name, valueUri: "http://example.org/fhir/synthetic" }
        ]
      )

      params = assert_refused_translate_request
      msg = parameter_named(params, "message")["valueString"]
      assert_not_equal missing_msg, msg
    end
  end

  test "GET translate refuses unknown query parameter foo" do
    seed_mapping
    missing_msg = missing_input_message_via_get
    get TRANSLATE_PATH, params: { code: "LOC-001", system: LOCAL_SYSTEM, foo: "bar" }, headers: headers

    params = assert_refused_translate_request
    assert_not_equal missing_msg, parameter_named(params, "message")["valueString"]
  end

  test "POST translate refuses unknown parameter foo" do
    seed_mapping
    missing_msg = missing_input_message_via_get
    post_translate_body(
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "code", valueCode: "LOC-001" },
        { name: "foo", valueString: "bar" }
      ]
    )

    params = assert_refused_translate_request
    assert_not_equal missing_msg, parameter_named(params, "message")["valueString"]
  end

  test "POST translate rejects a non-Parameters resource body" do
    post_translate_body(resourceType: "Bundle")

    assert_refused_translate_request
  end

  test "POST translate rejects a JSON array body" do
    post TRANSLATE_PATH, params: [].to_json, headers: headers

    assert_refused_translate_request
  end

  test "POST translate rejects parameter entry that is not an array" do
    post_translate_body(resourceType: "Parameters", parameter: {})

    assert_refused_translate_request
  end

  test "POST translate rejects code parameter with valueBoolean" do
    post_translate_body(
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "code", valueBoolean: true }
      ]
    )

    assert_refused_translate_request
  end

  test "POST translate rejects reverse parameter with string valueBoolean" do
    post_translate_body(
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "code", valueCode: "LOC-001" },
        { name: "reverse", valueBoolean: "true" }
      ]
    )

    assert_refused_translate_request
  end

  test "GET translate rejects NUL byte in code" do
    seed_mapping
    get TRANSLATE_PATH, params: { code: "LOC\u0000", system: LOCAL_SYSTEM }, headers: headers

    assert_refused_translate_request
  end

  test "POST translate rejects NUL byte in code" do
    seed_mapping
    post_translate_body(
      resourceType: "Parameters",
      parameter: [
        { name: "system", valueUri: LOCAL_SYSTEM },
        { name: "code", valueCode: "LOC\u0000" }
      ]
    )

    assert_refused_translate_request
  end

  test "GET translate unmatched match omits concept part" do
    map = seed_mapping
    Corvid::ConceptMapElement.create!(
      concept_map: map,
      source_code: "LOC-UNM",
      target_code: nil,
      equivalence: "unmatched"
    )

    get TRANSLATE_PATH, params: { code: "LOC-UNM", system: LOCAL_SYSTEM }, headers: headers

    assert_response :success
    params = parse_parameters
    assert_equal false, parameter_named(params, "result")["valueBoolean"]
    matches = match_parts(params)
    assert_equal 1, matches.size
    parts = matches.first.fetch("part")
    assert_nil parts.find { |p| p["name"] == "concept" }
    assert_equal "unmatched", parts.find { |p| p["name"] == "equivalence" }["valueCode"]
    assert_equal MAP_URL, parts.find { |p| p["name"] == "source" }["valueUri"]
  end

  test "missing tenant header returns 400" do
    get TRANSLATE_PATH, params: { code: "LOC-001", system: LOCAL_SYSTEM }, headers: headers.except("X-Tenant-Identifier")

    assert_response :bad_request
  end

  def assert_get_missing_input_refusal(query_string, missing_msg)
    get_translate_raw_query(query_string)

    assert_response :bad_request
    params = parse_parameters
    assert_equal false, parameter_named(params, "result")["valueBoolean"]
    assert_equal missing_msg, parameter_named(params, "message")["valueString"]
    assert_empty match_parts(params)
  end

  test "GET translate bare url key refuses missing input instead of ignoring the filter" do
    seed_mapping
    missing_msg = missing_input_message_via_get
    system_q = CGI.escape(LOCAL_SYSTEM)

    assert_get_missing_input_refusal("code=LOC-001&system=#{system_q}&url", missing_msg)
  end

  test "GET translate bare targetsystem key refuses missing input instead of ignoring the filter" do
    seed_mapping
    missing_msg = missing_input_message_via_get
    system_q = CGI.escape(LOCAL_SYSTEM)

    assert_get_missing_input_refusal("code=LOC-001&system=#{system_q}&targetsystem", missing_msg)
  end

  test "GET translate bare reverse key returns 400 with Parameters body" do
    seed_mapping
    missing_msg = missing_input_message_via_get
    system_q = CGI.escape(LOCAL_SYSTEM)

    assert_get_missing_input_refusal("code=LOC-001&system=#{system_q}&reverse", missing_msg)
  end

  test "GET translate empty url query value returns 400 with missing input message" do
    seed_mapping
    missing_msg = missing_input_message_via_get
    system_q = CGI.escape(LOCAL_SYSTEM)

    assert_get_missing_input_refusal("code=LOC-001&system=#{system_q}&url=", missing_msg)
  end

  # corvid#434 round 2: a Parameters body may not carry inputs outside
  # parameter[]. A top-level filter is never read as an absent filter.
  def post_translate_json(json)
    post TRANSLATE_PATH, params: json, headers: headers
  end

  def assert_post_missing_input_refusal(body, missing_msg)
    post_translate_json(body.to_json)

    assert_response :bad_request
    params = parse_parameters
    assert_equal false, parameter_named(params, "result")["valueBoolean"]
    assert_equal missing_msg, parameter_named(params, "message")["valueString"]
    assert_empty match_parts(params)
  end

  def code_and_system_parameters
    [ { name: "code", valueCode: "LOC-001" }, { name: "system", valueUri: LOCAL_SYSTEM } ]
  end

  test "POST translate top-level url outside parameter is missing input, not an ignored filter" do
    seed_mapping
    missing_msg = missing_input_message_via_get

    assert_post_missing_input_refusal(
      { resourceType: "Parameters", url: "http://example.org/nope", parameter: code_and_system_parameters },
      missing_msg
    )
  end

  test "POST translate top-level targetsystem outside parameter is missing input, not an ignored filter" do
    seed_mapping
    missing_msg = missing_input_message_via_get

    assert_post_missing_input_refusal(
      { resourceType: "Parameters", targetsystem: OTHER_TARGET_SYSTEM, parameter: code_and_system_parameters },
      missing_msg
    )
  end

  test "POST translate unknown top-level key is missing input" do
    seed_mapping
    missing_msg = missing_input_message_via_get

    assert_post_missing_input_refusal(
      { resourceType: "Parameters", foo: "bar", parameter: code_and_system_parameters },
      missing_msg
    )
  end

  test "POST translate body with only resourceType, id and parameter still translates" do
    seed_mapping
    post_translate_json(
      { resourceType: "Parameters", id: "synthetic-request-1", parameter: code_and_system_parameters }.to_json
    )

    assert_response :success
    params = parse_parameters
    assert_equal true, parameter_named(params, "result")["valueBoolean"]
    matches = match_parts(params)
    assert_equal 1, matches.size
    coding = matches.first.fetch("part").find { |p| p["name"] == "concept" }["valueCoding"]
    assert_equal "STD-100", coding["code"]
  end

  test "POST translate body with the allowed resource metadata keys still translates" do
    seed_mapping
    post_translate_json(
      {
        resourceType: "Parameters",
        id: "synthetic-request-2",
        meta: { tag: [ { system: "http://example.org/fhir/tags", code: "synthetic" } ] },
        implicitRules: "http://example.org/fhir/rules/synthetic",
        language: "en",
        parameter: code_and_system_parameters
      }.to_json
    )

    assert_response :success
    assert_equal true, parameter_named(parse_parameters, "result")["valueBoolean"]
  end
end
