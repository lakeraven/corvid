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

  def code_system_entry(concepts, url: IHS_TRIBE_URL, version: @version,
                        status: "active", content: "complete")
    resource = {
      "resourceType" => "CodeSystem",
      "url" => url,
      "version" => version,
      "concept" => concepts
    }
    resource["status"] = status unless status == :omit
    resource["content"] = content unless content == :omit
    { "resource" => resource }
  end

  def publish_expecting_put(server)
    result = publish
    assert_equal 2, server.request_count
    result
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

  test "GET search sends Cache-Control no-cache and url version query matching CodeSystem" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        assert_equal "no-cache", req[:headers]["cache-control"]
        assert_equal IHS_TRIBE_URL, req[:query]["url"]
        assert_equal @version, req[:query]["version"]
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  test "GET search non-200 success without PUT includes 203" do
    server = start_server do |req|
      assert_equal "GET", req[:method]
      StubTerminologyServer.http_response(203, search_bundle([]))
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :http_error, result.reason
    assert_equal 1, server.request_count
  end

  test "GET search non-200 success without PUT includes 206" do
    server = start_server do |req|
      StubTerminologyServer.http_response(206, search_bundle([]))
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :http_error, result.reason
    assert_equal 1, server.request_count
  end

  test "search Bundle with next link and no matching entry is malformed_response without PUT" do
    body = {
      "resourceType" => "Bundle",
      "type" => "searchset",
      "entry" => [],
      "link" => [ { "relation" => "next", "url" => "http://127.0.0.1/fhir/CodeSystem?_page=2" } ]
    }
    server = start_server do |req|
      assert_equal "GET", req[:method]
      StubTerminologyServer.http_response(200, body)
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :malformed_response, result.reason
    assert_equal 1, server.request_count
  end

  test "stored copy missing status and content triggers PUT not unchanged" do
    concepts = @code_system["concept"]
    entry = code_system_entry(concepts, status: :omit, content: :omit)
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([ entry ]))
      when "PUT"
        assert_equal "return=representation", req[:headers]["prefer"]
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  test "stored copy with retired status triggers PUT" do
    concepts = @code_system["concept"]
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(
          200,
          search_bundle([ code_system_entry(concepts, status: "retired") ])
        )
      when "PUT"
        StubTerminologyServer.http_response(200, JSON.parse(req[:body]))
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  test "stored copy with content not-present triggers PUT" do
    concepts = @code_system["concept"]
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(
          200,
          search_bundle([ code_system_entry(concepts, content: "not-present") ])
        )
      when "PUT"
        StubTerminologyServer.http_response(200, JSON.parse(req[:body]))
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  test "reordered concepts on server is unchanged when status and content match" do
    concepts = @code_system["concept"]
    reordered = concepts.reverse
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([ code_system_entry(reordered) ]))
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :unchanged, result.status
    assert_equal 1, server.request_count
  end

  test "server concept extras ignored for unchanged comparison" do
    concepts = @code_system["concept"].map do |c|
      c.merge("designation" => [ { "language" => "en", "value" => "extra" } ])
    end
    server = start_server do |req|
      StubTerminologyServer.http_response(200, search_bundle([ code_system_entry(concepts) ]))
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :unchanged, result.status
    assert_equal 1, server.request_count
  end

  test "PUT sends Prefer return representation" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        assert_equal "return=representation", req[:headers]["prefer"]
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  test "PUT 201 with matching CodeSystem body is published" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        put_body = JSON.parse(req[:body])
        echoed = put_body.merge("id" => "server-assigned")
        StubTerminologyServer.http_response(201, echoed)
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  %w[OperationOutcome html empty wrong_version].each do |variant|
    test "PUT 200 without valid CodeSystem echo yields outcome_unknown (#{variant})" do
      server = start_server do |req|
        case req[:method]
        when "GET"
          StubTerminologyServer.http_response(200, search_bundle([]))
        when "PUT"
          body = case variant
          when "OperationOutcome"
                   { "resourceType" => "OperationOutcome", "issue" => [] }
          when "html"
                   "<html><body>synthetic</body></html>"
          when "empty"
                   ""
          when "wrong_version"
                   @code_system.merge("version" => "b" * 64)
          end
          content_type = variant == "html" ? "text/html" : "application/fhir+json"
          StubTerminologyServer.http_response(200, body, content_type: content_type)
        end
      end
      configure_server(url: server.base_url)

      result = publish_expecting_put(server)
      assert_equal :could_not_publish, result.status
      assert_equal :outcome_unknown, result.reason
    end
  end

  test "hang on PUT after successful GET yields outcome_unknown not timeout" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        sleep
      end
    end
    configure_server(url: server.base_url, timeout: 0.2)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :outcome_unknown, result.reason
    assert_operator server.request_count, :>=, 2
  end

  test "PUT connection dropped after GET succeeds yields outcome_unknown" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        nil
      end
    end
    configure_server(url: server.base_url, timeout: 2)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :outcome_unknown, result.reason
    assert_equal 2, server.request_count
  end

  # Round-2 review (#437) Group A — expected to fail until echo/search parity is tightened.

  %w[missing_concept empty_concept not_present_content].each do |echo_variant|
    test "round2 A1 PUT 201 echo with matching url and version but incomplete copy is outcome_unknown (#{echo_variant})" do
      server = start_server do |req|
        case req[:method]
        when "GET"
          StubTerminologyServer.http_response(200, search_bundle([]))
        when "PUT"
          put_body = JSON.parse(req[:body])
          echoed = put_body.merge("id" => "server-assigned")
          echoed = echoed.dup.tap { |h| h.delete("concept") } if echo_variant == "missing_concept"
          echoed = echoed.merge("concept" => []) if echo_variant == "empty_concept"
          echoed = echoed.merge("content" => "not-present") if echo_variant == "not_present_content"
          StubTerminologyServer.http_response(201, echoed)
        else
          flunk "unexpected #{req[:method]}"
        end
      end
      configure_server(url: server.base_url)

      result = publish_expecting_put(server)
      assert_equal :could_not_publish, result.status
      assert_equal :outcome_unknown, result.reason
    end
  end

  test "round2 A2 search with one identical match and next link is malformed_response without PUT" do
    concepts = @code_system["concept"]
    body = search_bundle([ code_system_entry(concepts) ])
    body["link"] = [ { "relation" => "next", "url" => "http://127.0.0.1/fhir/CodeSystem?_page=2" } ]
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, body)
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :malformed_response, result.reason
    assert_equal 1, server.request_count
  end

  test "round2 A3 stored concept with nested concept array is not unchanged" do
    concepts = @code_system["concept"].map(&:dup)
    concepts.first["concept"] = [ { "code" => "nested", "display" => "Synthetic nested" } ]
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([ code_system_entry(concepts) ]))
      when "PUT"
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  test "round2 A3 stored concept with duplicate status properties is not unchanged" do
    concepts = @code_system["concept"].map(&:dup)
    concepts.first["property"] = [
      { "code" => "status", "valueCode" => "active" },
      { "code" => "status", "valueCode" => "retired" }
    ]
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([ code_system_entry(concepts) ]))
      when "PUT"
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  # Round-2 review (#437) Group B — pins current behaviour.

  test "round2 B1 stored copy with flipped concept status triggers PUT not unchanged" do
    concepts = @code_system["concept"].deep_dup
    concepts.first["property"] = [ { "code" => "status", "valueCode" => "retired" } ]
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([ code_system_entry(concepts) ]))
      when "PUT"
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  test "round2 B2 decoys with same url other version and other url same version yield PUT" do
    concepts = @code_system["concept"]
    server = start_server do |req|
      case req[:method]
      when "GET"
        body = search_bundle(
          [
            code_system_entry(concepts, version: "b" * 64),
            code_system_entry(concepts, url: "http://example.org/synthetic-other")
          ]
        )
        StubTerminologyServer.http_response(200, body)
      when "PUT"
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  test "round2 B3 searchset Bundle without entry key is empty and publishes" do
    body = { "resourceType" => "Bundle", "type" => "searchset" }
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, body)
      when "PUT"
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end

  test "round2 B4 search Bundle entry not an array is malformed_response without PUT" do
    body = { "resourceType" => "Bundle", "type" => "searchset", "entry" => { "resource" => {} } }
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, body)
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish
    assert_equal :could_not_publish, result.status
    assert_equal :malformed_response, result.reason
    assert_equal 1, server.request_count
  end

  test "round2 B5 PUT 202 is http_error" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        StubTerminologyServer.http_response(202, @code_system)
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :could_not_publish, result.status
    assert_equal :http_error, result.reason
  end

  test "round2 B6 PUT echo with different url is outcome_unknown" do
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        echoed = @code_system.merge("url" => "http://example.org/synthetic-other")
        StubTerminologyServer.http_response(201, echoed)
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :could_not_publish, result.status
    assert_equal :outcome_unknown, result.reason
  end

  test "round2 B7 non-CodeSystem entry with matching url and version is ignored for match" do
    foreign = {
      "resource" => {
        "resourceType" => "Organization",
        "url" => IHS_TRIBE_URL,
        "version" => @version,
        "name" => "Synthetic decoy"
      }
    }
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([ foreign ]))
      when "PUT"
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      else
        flunk "unexpected #{req[:method]}"
      end
    end
    configure_server(url: server.base_url)

    result = publish_expecting_put(server)
    assert_equal :published, result.status
  end
end
