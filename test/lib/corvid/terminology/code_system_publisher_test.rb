# frozen_string_literal: true

require "test_helper"
require "json"
require_relative "../../../support/stub_terminology_server"
require_relative "../../../support/scb_table_fixture_helper"

class Corvid::Terminology::CodeSystemPublisherTest < ActiveSupport::TestCase
  include ScbTableFixtureHelper

  IHS_TRIBE_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-scb-tribe"

  setup do
    config = Corvid.configuration
    @saved_url = config.terminology_translate_url
    @saved_timeout = config.terminology_translate_timeout
    @servers = []
    @version = "a" * 64
    @code_system = sample_code_system(@version)
  end

  teardown do
    @servers.each(&:stop)
    Corvid.configure do |c|
      c.terminology_translate_url = @saved_url
      c.terminology_translate_timeout = @saved_timeout
    end
  end

  def configure_server(url:, timeout: 10)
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

  def publish(hash = @code_system)
    Corvid::Terminology::CodeSystemPublisher.new.publish(hash)
  end

  def sample_code_system(version)
    {
      "resourceType" => "CodeSystem",
      "url" => IHS_TRIBE_URL,
      "version" => version,
      "status" => "active",
      "content" => "complete",
      "concept" => [
        {
          "code" => "901",
          "display" => "Synthetic Tribe Alpha",
          "property" => [ { "code" => "status", "valueCode" => "active" } ]
        },
        {
          "code" => "904",
          "display" => "Synthetic Tribe Delta",
          "property" => [ { "code" => "status", "valueCode" => "retired" } ]
        }
      ]
    }
  end

  def search_bundle(entries)
    { "resourceType" => "Bundle", "type" => "searchset", "entry" => entries }
  end

  def code_system_entry(concepts, url: IHS_TRIBE_URL, version: @version)
    {
      "resource" => {
        "resourceType" => "CodeSystem",
        "url" => url,
        "version" => version,
        "concept" => concepts
      }
    }
  end

  test "not configured returns could_not_publish without HTTP" do
    configure_server(url: nil)
    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :not_configured, result.reason
  end

  test "GET search non-2xx yields http_error and no PUT" do
    server = start_server do |req|
      assert_equal "GET", req[:method]
      assert_equal "/fhir/CodeSystem", req[:path]
      StubTerminologyServer.http_response(500, { "resourceType" => "OperationOutcome" })
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :http_error, result.reason
    assert_equal 1, server.request_count
  end

  test "GET search unparsable body yields malformed_response and no PUT" do
    server = start_server do |req|
      assert_equal "GET", req[:method]
      StubTerminologyServer.http_response(200, "not-json", content_type: "text/plain")
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :malformed_response, result.reason
    assert_equal 1, server.request_count
  end

  test "GET search not a Bundle yields malformed_response" do
    server = start_server do |req|
      StubTerminologyServer.http_response(200, { "resourceType" => "CodeSystem" })
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :malformed_response, result.reason
    assert_equal 1, server.request_count
  end

  test "more than one matching CodeSystem entry is ambiguous with no PUT" do
    concepts = @code_system["concept"]
    server = start_server do |req|
      assert_equal "GET", req[:method]
      body = search_bundle([ code_system_entry(concepts), code_system_entry(concepts) ])
      StubTerminologyServer.http_response(200, body)
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :ambiguous, result.reason
    assert_equal 1, server.request_count
  end

  test "exactly one matching CodeSystem with identical concepts is unchanged" do
    concepts = @code_system["concept"]
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([ code_system_entry(concepts) ]))
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :unchanged, result.status
    assert_nil result.reason
    assert_equal 1, server.request_count
  end

  test "ignores Bundle entries that are not matching url and version" do
    concepts = @code_system["concept"]
    server = start_server do |req|
      body = search_bundle(
        [
          { "resource" => { "resourceType" => "OperationOutcome" } },
          code_system_entry(concepts, url: "http://example.org/other", version: "v1"),
          code_system_entry(concepts)
        ]
      )
      StubTerminologyServer.http_response(200, body)
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :unchanged, result.status
    assert_equal 1, server.request_count
  end

  test "empty search issues PUT and published on 201" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        assert_equal "/fhir/CodeSystem", req[:path]
        assert_equal IHS_TRIBE_URL, req[:query]["url"]
        assert_equal @version, req[:query]["version"]
        assert_equal "application/fhir+json", req[:headers]["content-type"]
        put_body = JSON.parse(req[:body])
        assert_equal @code_system["concept"], put_body["concept"]
        StubTerminologyServer.http_response(201, put_body)
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :published, result.status
    assert_nil result.reason
    assert_equal 2, server.request_count
  end

  test "differing concepts triggers PUT" do
    different = sample_code_system(@version)
    different["concept"].first["display"] = "Changed display"
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(
          200,
          search_bundle([ code_system_entry(@code_system["concept"]) ])
        )
      when "PUT"
        StubTerminologyServer.http_response(200, JSON.parse(req[:body]))
      end
    end
    configure_server(url: server.base_url)

    result = publish(different)
    assert_equal :published, result.status
    assert_equal 2, server.request_count
  end

  test "PUT non-success yields could_not_publish http_error" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        StubTerminologyServer.http_response(500, { "resourceType" => "OperationOutcome" })
      end
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :http_error, result.reason
    assert_equal 2, server.request_count
  end

  test "PUT redirect is not followed" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        StubTerminologyServer.http_response(301, "", content_type: "text/plain")
      end
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :http_error, result.reason
    assert_equal 2, server.request_count
  end

  test "connection refused yields unreachable" do
    port = StubTerminologyServer.closed_port
    configure_server(url: "http://127.0.0.1:#{port}/fhir")
    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :unreachable, result.reason
  end

  test "hang on GET yields timeout" do
    server = start_server do |_req|
      sleep
    end
    server.hang_after_accept!
    configure_server(url: server.base_url, timeout: 0.2)
    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :timeout, result.reason
  end
end
