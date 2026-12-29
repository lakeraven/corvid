# frozen_string_literal: true

require "test_helper"
require "ostruct"
require "corvid"
require_relative "../../../support/stub_terminology_server"

class Corvid::Terminology::TranslatorTest < ActiveSupport::TestCase
  IHS_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-ihs"
  SNOMED_SYSTEM = "http://snomed.info/sct"

  setup do
    config = Corvid.configuration
    @saved_url = config.terminology_translate_url
    @saved_timeout = config.terminology_translate_timeout
    @servers = []
  end

  teardown do
    @servers.each(&:stop)
    Corvid.configure do |c|
      c.terminology_translate_url = @saved_url
      c.terminology_translate_timeout = @saved_timeout
    end
  end

  def configure_translate(url:, timeout: 10)
    Corvid.configure do |c|
      c.terminology_translate_url = url
      c.terminology_translate_timeout = timeout
    end
  end

  def start_server(&handler)
    server = StubTerminologyServer.start(&handler)
    @servers << server
    server
  end

  def translate(**kwargs)
    Corvid::Terminology::Translator.new.translate(**kwargs)
  end

  def assert_could_not_determine(result, reason:)
    assert result.could_not_determine?, "expected could_not_determine, got #{result.status.inspect}"
    refute result.matched?
    refute result.no_match?
    assert_nil result.target
    assert_nil result.equivalence
    assert_equal [], result.matches
    assert_equal reason, result.reason
  end

  def assert_no_match(result)
    assert result.no_match?, "expected no_match, got #{result.status.inspect}"
    refute result.matched?
    refute result.could_not_determine?
    assert_nil result.target
    assert_nil result.equivalence
    assert_equal [], result.matches
    assert_nil result.reason
  end

  test "configuration defaults for terminology translate" do
    assert_respond_to Corvid.configuration, :terminology_translate_url
    assert_respond_to Corvid.configuration, :terminology_translate_timeout
    assert_nil Corvid.configuration.terminology_translate_url
    assert_equal 10, Corvid.configuration.terminology_translate_timeout
  end

  test "matched code returns single target and equivalence from server" do
    server = start_server do |req|
      assert_equal "GET", req[:method]
      assert req[:path].end_with?(StubTerminologyServer::TRANSLATE_PATH)
      assert_equal "SYN-001", req[:query]["code"]
      assert_equal IHS_SYSTEM, req[:query]["system"]
      assert_equal SNOMED_SYSTEM, req[:query]["targetsystem"]
      refute_includes req[:query], "reverse"
      body = StubTerminologyServer.parameters_resource(
        result: true,
        matches: [
          { equivalence: "equivalent", system: SNOMED_SYSTEM, code: "0000001" }
        ]
      )
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert result.matched?
    assert_equal "0000001", result.target
    assert_equal "equivalent", result.equivalence
    assert_equal 1, result.matches.size
    assert_equal({ code: "0000001", system: SNOMED_SYSTEM, equivalence: "equivalent" }, result.matches.first)
    assert_equal 1, server.request_count
  end

  test "reverse translation sends reverse=true and maps SNOMED back to IHS" do
    server = start_server do |req|
      assert_equal "true", req[:query]["reverse"]
      assert_equal "0000001", req[:query]["code"]
      assert_equal SNOMED_SYSTEM, req[:query]["system"]
      assert_equal IHS_SYSTEM, req[:query]["targetsystem"]
      body = StubTerminologyServer.parameters_resource(
        result: true,
        matches: [
          { equivalence: "relatedto", system: IHS_SYSTEM, code: "SYN-001" }
        ]
      )
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: "#{server.base_url}/")

    result = translate(
      code: "0000001",
      system: SNOMED_SYSTEM,
      target_system: IHS_SYSTEM,
      reverse: true
    )
    assert result.matched?
    assert_equal "SYN-001", result.target
    assert_equal "relatedto", result.equivalence
  end

  test "unmapped code with result false is explicit no-match" do
    server = start_server do |_req|
      body = StubTerminologyServer.parameters_resource(result: false)
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-999", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_no_match(result)
  end

  test "only unmatched equivalence parts yield no_match when result is false" do
    server = start_server do |_req|
      body = StubTerminologyServer.parameters_resource(
        result: false,
        matches: [
          { equivalence: "unmatched", system: SNOMED_SYSTEM, code: "0000099" }
        ]
      )
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-998", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_no_match(result)
  end

  test "multiple distinct usable targets are matched without picking one" do
    server = start_server do |_req|
      body = StubTerminologyServer.parameters_resource(
        result: true,
        matches: [
          { equivalence: "equivalent", system: SNOMED_SYSTEM, code: "0000001" },
          { equivalence: "equivalent", system: SNOMED_SYSTEM, code: "0000002" }
        ]
      )
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert result.matched?
    assert_nil result.target
    assert_nil result.equivalence
    assert_equal 2, result.matches.size
  end

  test "one target with two equivalences leaves equivalence nil" do
    server = start_server do |_req|
      body = StubTerminologyServer.parameters_resource(
        result: true,
        matches: [
          { equivalence: "equivalent", system: SNOMED_SYSTEM, code: "0000001" },
          { equivalence: "wider", system: SNOMED_SYSTEM, code: "0000001" }
        ]
      )
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert result.matched?
    assert_equal "0000001", result.target
    assert_nil result.equivalence
    assert_equal 2, result.matches.size
    assert_equal %w[equivalent wider].sort,
      result.matches.map { |match| match[:equivalence] }.sort
  end

  test "duplicate identical match entries collapse to one with target and equivalence" do
    duplicate_match = { equivalence: "equivalent", system: SNOMED_SYSTEM, code: "0000001" }
    server = start_server do |_req|
      body = StubTerminologyServer.parameters_resource(
        result: true,
        matches: [ duplicate_match, duplicate_match.dup ]
      )
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert result.matched?
    assert_equal "0000001", result.target
    assert_equal "equivalent", result.equivalence
    assert_equal 1, result.matches.size
    assert_equal({ code: "0000001", system: SNOMED_SYSTEM, equivalence: "equivalent" },
      result.matches.first)
  end

  test "blank inputs are invalid_request with no HTTP call" do
    server = start_server do |_req|
      flunk("invalid request must not call the terminology server")
    end
    configure_translate(url: server.base_url)

    [ { code: "", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM },
      { code: "SYN-001", system: nil, target_system: SNOMED_SYSTEM },
      { code: "SYN-001", system: IHS_SYSTEM, target_system: "  " } ].each do |args|
      result = translate(**args)
      assert_could_not_determine(result, reason: :invalid_request)
    end
    assert_equal 0, server.request_count
  end

  test "unset or invalid base URL is not_configured with no HTTP call" do
    server = start_server do |_req|
      flunk("not configured must not call the terminology server")
    end

    [ nil, "", "  ", "ftp://example.com/fhir", "http:///fhir" ].each do |url|
      configure_translate(url: url)
      result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
      assert_could_not_determine(result, reason: :not_configured)
    end
    assert_equal 0, server.request_count
  end

  test "HTTP 500 is could_not_determine http_error even when body says no match" do
    server = start_server do |_req|
      body = StubTerminologyServer.parameters_resource(result: false)
      StubTerminologyServer.http_response(500, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_could_not_determine(result, reason: :http_error)
  end

  test "missing result parameter is malformed_response" do
    server = start_server do |_req|
      body = { "resourceType" => "Parameters", "parameter" => [] }
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_could_not_determine(result, reason: :malformed_response)
  end

  test "result true without usable match is malformed_response" do
    server = start_server do |_req|
      body = StubTerminologyServer.parameters_resource(result: true)
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_could_not_determine(result, reason: :malformed_response)
  end

  test "usable match in wrong target system is malformed_response never no_match" do
    server = start_server do |_req|
      body = StubTerminologyServer.parameters_resource(
        result: true,
        matches: [
          { equivalence: "equivalent", system: IHS_SYSTEM, code: "SYN-001" }
        ]
      )
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_could_not_determine(result, reason: :malformed_response)
    refute result.no_match?
  end

  test "read timeout yields could_not_determine timeout and only one request" do
    server = start_server { |_req| nil }
    server.hang_after_accept!
    configure_translate(url: server.base_url, timeout: 0.2)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_could_not_determine(result, reason: :timeout)
    assert_equal 1, server.request_count
  end

  test "connection refused yields unreachable" do
    port = StubTerminologyServer.closed_port
    configure_translate(url: "http://127.0.0.1:#{port}/fhir", timeout: 1)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_could_not_determine(result, reason: :unreachable)
  end

  test "non-JSON body is malformed_response" do
    server = start_server do |_req|
      StubTerminologyServer.http_response(200, "not json", content_type: "text/plain")
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_could_not_determine(result, reason: :malformed_response)
  end

  test "HTTP redirect is not followed" do
    server = start_server do |_req|
      location = "#{server.base_url}#{StubTerminologyServer::TRANSLATE_PATH}"
      reason = StubTerminologyServer::HTTP_REASONS[302]
      "HTTP/1.1 302 #{reason}\r\nLocation: #{location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_could_not_determine(result, reason: :http_error)
    assert_equal 1, server.request_count
  end

  test "injectable adapter is used instead of HTTP" do
    recorded = {}
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:translate) do |**kwargs|
      recorded.replace(kwargs)
      OpenStruct.new(
        status: :matched,
        matched?: true,
        no_match?: false,
        could_not_determine?: false,
        target: "0000001",
        equivalence: "equal",
        matches: [ { code: "0000001", system: SNOMED_SYSTEM, equivalence: "equal" } ],
        reason: nil
      )
    end

    server = start_server { flunk("injected adapter must not use HTTP") }
    configure_translate(url: server.base_url)
    result = Corvid::Terminology::Translator.new(adapter: fake_adapter).translate(
      code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM, reverse: true
    )
    assert result.matched?
    assert_equal "0000001", result.target
    assert_equal({ code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM, reverse: true }, recorded)
    assert_equal 0, server.request_count
  end

  test "translate never raises for failure paths" do
    configure_translate(url: nil)
    assert_nothing_raised do
      translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    end
  end

  test "Accept header requests FHIR JSON" do
    server = start_server do |req|
      assert_equal "application/fhir+json", req[:headers]["accept"]
      body = StubTerminologyServer.parameters_resource(result: false)
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)
    translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_equal 1, server.request_count
  end

  MALFORMED_200_RESPONSE_BODIES = [
    [
      "resourceType is not Parameters",
      { "resourceType" => "OperationOutcome", "issue" => [] }
    ],
    [
      "JSON root is an array",
      [ { "resourceType" => "Parameters", "parameter" => [] } ]
    ],
    [
      "parameter is not an array",
      { "resourceType" => "Parameters", "parameter" => "x" }
    ],
    [
      "parameter entry is not an object",
      { "resourceType" => "Parameters", "parameter" => [ "entry" ] }
    ],
    [
      "duplicate result parameters",
      {
        "resourceType" => "Parameters",
        "parameter" => [
          { "name" => "result", "valueBoolean" => true },
          { "name" => "result", "valueBoolean" => false }
        ]
      }
    ],
    [
      "result encoded as string false",
      {
        "resourceType" => "Parameters",
        "parameter" => [
          { "name" => "result", "valueString" => "false" }
        ]
      }
    ],
    [
      "result false with usable match",
      StubTerminologyServer.parameters_resource(
        result: false,
        matches: [
          { equivalence: "equivalent", system: SNOMED_SYSTEM, code: "0000001" }
        ]
      )
    ],
    [
      "match without equivalence",
      {
        "resourceType" => "Parameters",
        "parameter" => [
          { "name" => "result", "valueBoolean" => true },
          {
            "name" => "match",
            "part" => [
              {
                "name" => "concept",
                "valueCoding" => { "system" => SNOMED_SYSTEM, "code" => "0000001" }
              }
            ]
          }
        ]
      }
    ],
    [
      "match with unknown equivalence",
      StubTerminologyServer.parameters_resource(
        result: true,
        matches: [
          { equivalence: "sameish", system: SNOMED_SYSTEM, code: "0000001" }
        ]
      )
    ],
    [
      "match without concept",
      {
        "resourceType" => "Parameters",
        "parameter" => [
          { "name" => "result", "valueBoolean" => true },
          {
            "name" => "match",
            "part" => [
              { "name" => "equivalence", "valueCode" => "equivalent" }
            ]
          }
        ]
      }
    ],
    [
      "concept without code",
      {
        "resourceType" => "Parameters",
        "parameter" => [
          { "name" => "result", "valueBoolean" => true },
          {
            "name" => "match",
            "part" => [
              { "name" => "equivalence", "valueCode" => "equivalent" },
              { "name" => "concept", "valueCoding" => { "system" => SNOMED_SYSTEM } }
            ]
          }
        ]
      }
    ],
    [
      "concept with blank code",
      StubTerminologyServer.parameters_resource(
        result: true,
        matches: [
          { equivalence: "equivalent", system: SNOMED_SYSTEM, code: "   " }
        ]
      )
    ],
    [
      "concept without system",
      {
        "resourceType" => "Parameters",
        "parameter" => [
          { "name" => "result", "valueBoolean" => true },
          {
            "name" => "match",
            "part" => [
              { "name" => "equivalence", "valueCode" => "equivalent" },
              { "name" => "concept", "valueCoding" => { "code" => "0000001" } }
            ]
          }
        ]
      }
    ],
    [
      "result true with only disjoint match",
      StubTerminologyServer.parameters_resource(
        result: true,
        matches: [
          { equivalence: "disjoint", system: SNOMED_SYSTEM, code: "0000001" }
        ]
      )
    ],
    [
      "match part is not an array",
      {
        "resourceType" => "Parameters",
        "parameter" => [
          { "name" => "result", "valueBoolean" => true },
          { "name" => "match", "part" => "not-an-array" }
        ]
      }
    ]
  ].freeze

  test "malformed HTTP 200 FHIR translate bodies yield malformed_response" do
    MALFORMED_200_RESPONSE_BODIES.each do |label, body|
      server = start_server do |_req|
        StubTerminologyServer.http_response(200, body)
      end
      configure_translate(url: server.base_url)

      result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
      assert result.could_not_determine?, "#{label}: expected could_not_determine, got #{result.status.inspect}"
      refute result.no_match?, label
      assert_nil result.target, label
      assert_equal [], result.matches, label
      assert_equal :malformed_response, result.reason, label
    end
  end

  test "same code string in target system is a legitimate matched identity map" do
    server = start_server do |_req|
      body = StubTerminologyServer.parameters_resource(
        result: true,
        matches: [
          { equivalence: "equivalent", system: SNOMED_SYSTEM, code: "SYN-001" }
        ]
      )
      StubTerminologyServer.http_response(200, body)
    end
    configure_translate(url: server.base_url)

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert result.matched?
    assert_equal "SYN-001", result.target
    assert_equal "equivalent", result.equivalence
    assert_equal 1, result.matches.size
    assert_equal({ code: "SYN-001", system: SNOMED_SYSTEM, equivalence: "equivalent" }, result.matches.first)
  end

  DIRECTIONAL_EQUIVALENCES = %w[wider narrower subsumes specializes].freeze
  DIRECTION_FREE_EQUIVALENCES = %w[equivalent equal relatedto inexact].freeze

  test "reverse translation clears directional equivalence on result and each match" do
    DIRECTIONAL_EQUIVALENCES.each do |equivalence|
      server = start_server do |req|
        assert_equal "true", req[:query]["reverse"]
        body = StubTerminologyServer.parameters_resource(
          result: true,
          matches: [
            { equivalence: equivalence, system: IHS_SYSTEM, code: "SYN-001" }
          ]
        )
        StubTerminologyServer.http_response(200, body)
      end
      configure_translate(url: server.base_url)

      result = translate(
        code: "0000001",
        system: SNOMED_SYSTEM,
        target_system: IHS_SYSTEM,
        reverse: true
      )
      assert result.matched?, equivalence
      assert_equal "SYN-001", result.target, equivalence
      assert_nil result.equivalence, equivalence
      assert_equal 1, result.matches.size, equivalence
      assert_equal({ code: "SYN-001", system: IHS_SYSTEM, equivalence: nil }, result.matches.first, equivalence)
    end
  end

  test "reverse translation leaves direction-free equivalence unchanged" do
    DIRECTION_FREE_EQUIVALENCES.each do |equivalence|
      server = start_server do |req|
        assert_equal "true", req[:query]["reverse"]
        body = StubTerminologyServer.parameters_resource(
          result: true,
          matches: [
            { equivalence: equivalence, system: IHS_SYSTEM, code: "SYN-001" }
          ]
        )
        StubTerminologyServer.http_response(200, body)
      end
      configure_translate(url: server.base_url)

      result = translate(
        code: "0000001",
        system: SNOMED_SYSTEM,
        target_system: IHS_SYSTEM,
        reverse: true
      )
      assert result.matched?, equivalence
      assert_equal "SYN-001", result.target, equivalence
      assert_equal equivalence, result.equivalence, equivalence
      assert_equal({ code: "SYN-001", system: IHS_SYSTEM, equivalence: equivalence },
        result.matches.first, equivalence)
    end
  end

  test "forward translation preserves directional equivalence from server" do
    DIRECTIONAL_EQUIVALENCES.each do |equivalence|
      server = start_server do |req|
        refute_includes req[:query], "reverse"
        body = StubTerminologyServer.parameters_resource(
          result: true,
          matches: [
            { equivalence: equivalence, system: SNOMED_SYSTEM, code: "0000001" }
          ]
        )
        StubTerminologyServer.http_response(200, body)
      end
      configure_translate(url: server.base_url)

      result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM, reverse: false)
      assert result.matched?, equivalence
      assert_equal "0000001", result.target, equivalence
      assert_equal equivalence, result.equivalence, equivalence
      assert_equal({ code: "0000001", system: SNOMED_SYSTEM, equivalence: equivalence },
        result.matches.first, equivalence)
    end
  end

  test "terminology translate URL with embedded credentials is not_configured with no HTTP call" do
    server = start_server do |_req|
      flunk("URL with userinfo must not call the terminology server")
    end
    configure_translate(url: "http://user:secret@127.0.0.1:#{server.port}/fhir")

    result = translate(code: "SYN-001", system: IHS_SYSTEM, target_system: SNOMED_SYSTEM)
    assert_could_not_determine(result, reason: :not_configured)
    assert_equal 0, server.request_count
  end
end
