# frozen_string_literal: true

require "test_helper"
require "json"
require "rake"
require_relative "../../support/stub_terminology_server"
require_relative "../../support/scb_table_fixture_helper"

class CorvidTerminologyRakeTest < ActiveSupport::TestCase
  include ScbTableFixtureHelper

  RAKE_PATH = Corvid::Engine.root.join("lib/tasks/corvid_terminology.rake").to_s
  TASK_NAME = "corvid:terminology:load"

  setup do
    @tmpdir = Dir.mktmpdir("scb_rake")
    @servers = []
    config = Corvid.configuration
    @saved_url = config.terminology_translate_url
    @saved_timeout = config.terminology_translate_timeout
  end

  teardown do
    @servers.each(&:stop)
    FileUtils.rm_rf(@tmpdir)
    Corvid.configure do |c|
      c.terminology_translate_url = @saved_url
      c.terminology_translate_timeout = @saved_timeout
    end
    Corvid.reset_configuration!
  end

  def load_load_task!
    flunk "expected rake task at #{RAKE_PATH}" unless File.exist?(RAKE_PATH)

    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task[TASK_NAME].reenable
  end

  def write_tribe_valid(name = "tribe_valid.csv")
    path = File.join(@tmpdir, name)
    write_scb_crlf(path, TRIBE_VALID_ROWS)
    path
  end

  def configure_server(url)
    Corvid.configure do |c|
      c.terminology_translate_url = url
      c.terminology_translate_timeout = 10
    end
  end

  def start_server(&handler)
    server = StubTerminologyServer.start(&handler)
    @servers << server
    server
  end

  def invoke_load!(path, table)
    out = err = nil
    status = 0
    out, err = capture_io do
      begin
        Rake::Task[TASK_NAME].invoke(path, table)
      rescue SystemExit => e
        status = e.status
      end
    end
    Rake::Task[TASK_NAME].reenable
    [ out, err, status ]
  end

  def search_bundle(entries)
    { "resourceType" => "Bundle", "type" => "searchset", "entry" => entries }
  end

  test "load prints coverage report and exits zero when published" do
    load_load_task!
    path = write_tribe_valid
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
      end
    end
    configure_server(server.base_url)

    out, _err, status = invoke_load!(path, "tribe")

    assert_equal 0, status
    assert_includes out, "table: tribe"
    assert_includes out, "source rows: 4"
    assert_includes out, "loaded concepts: 4"
    assert_includes out, "rejected rows: 0"
    assert_includes out, "result: published"
    refute_match(/Synthetic Tribe/, out)
    assert_operator server.request_count, :>=, 2
  end

  test "refused parse prints refused errors exits non-zero and sends no HTTP" do
    load_load_task!
    path = File.join(@tmpdir, "page.html")
    File.binwrite(path, "<html></html>\r\n")
    server = start_server do |_req|
      flunk "server must not be contacted when parse is refused"
    end
    configure_server(server.base_url)

    out, _err, status = invoke_load!(path, "tribe")

    refute_equal 0, status
    assert_includes out, "source rows: not read"
    assert_includes out, "loaded concepts: 0"
    assert_includes out, "refused: html_page"
    assert_includes out, "result: refused"
    assert_equal 0, server.request_count
  end

  test "could-not-publish exits non-zero with reason and zero loaded concepts in report" do
    load_load_task!
    path = write_tribe_valid
    server = start_server do |req|
      case req[:method]
      when "GET"
        StubTerminologyServer.http_response(200, search_bundle([]))
      when "PUT"
        StubTerminologyServer.http_response(500, { "resourceType" => "OperationOutcome" })
      end
    end
    configure_server(server.base_url)

    out, _err, status = invoke_load!(path, "tribe")

    refute_equal 0, status
    assert_includes out, "loaded concepts: 0"
    assert_match(/result: could-not-publish \(http_error\)/, out)
  end
end
