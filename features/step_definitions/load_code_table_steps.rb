# frozen_string_literal: true

require "json"
require "open3"
require "rake"
require_relative "../../test/support/stub_terminology_server"
require_relative "../../test/support/scb_table_fixture_helper"

module ScbLoadSteps
  include ScbTableFixtureHelper

  TASK_NAME = "corvid:terminology:load"
  RAKE_PATH = Corvid::Engine.root.join("lib/tasks/corvid_terminology.rake").to_s
  TRIBE_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-scb-tribe"

  def scb_saved_config
    @scb_saved_config ||= {}
  end

  def restore_scb_config!
    saved = scb_saved_config
    return if saved.empty?

    Corvid.configure do |c|
      c.terminology_translate_url = saved[:url]
      c.terminology_translate_timeout = saved[:timeout]
    end
    scb_saved_config.clear
  end

  def save_scb_config!
    config = Corvid.configuration
    scb_saved_config[:url] = config.terminology_translate_url
    scb_saved_config[:timeout] = config.terminology_translate_timeout
  end

  def stop_scb_server!
    @scb_server&.stop
    @scb_server = nil
  end

  def scb_server
    @scb_server
  end

  def scb_requests
    scb_server&.requests || []
  end

  def scb_table_path
    @scb_table_path or raise "SCB table path not set"
  end

  def scb_table_payload
    @scb_table_payload or raise "SCB table payload not set"
  end

  def scb_load_output
    @scb_load_output or raise "SCB load not run yet"
  end
end

World(ScbLoadSteps)

Before("@terminology_scb_load") do
  save_scb_config!
  @scb_tmpdir = Dir.mktmpdir("scb_cucumber")
end

After("@terminology_scb_load") do
  stop_scb_server!
  restore_scb_config!
  FileUtils.rm_rf(@scb_tmpdir) if @scb_tmpdir
  @scb_table_path = nil
  @scb_table_payload = nil
  @scb_load_output = nil
  @scb_load_status = nil
end

Given("an SCB load stub terminology server") do
  stop_scb_server!
  @scb_server = StubTerminologyServer.start do |_req|
    StubTerminologyServer.http_response(404, '{"error":"unset scb handler"}')
  end
  Corvid.configure do |c|
    c.terminology_translate_url = @scb_server.base_url
    c.terminology_translate_timeout = 10
  end
end

Given("SCB rake tasks are loaded") do
  raise "missing #{RAKE_PATH}" unless File.exist?(RAKE_PATH)

  Rails.application.load_tasks if Rake::Task.tasks.empty?
  Rake::Task[TASK_NAME].reenable
end

Given("a synthetic SCB tribe table file with three active and one inactive row") do
  path = File.join(@scb_tmpdir, "tribe_valid.csv")
  payload = write_scb_crlf(path, TRIBE_VALID_ROWS)
  @scb_table_path = path
  @scb_table_payload = payload
end

Given("an SCB table file for slug {string} with defect {string}") do |_slug, defect|
  path = File.join(@scb_tmpdir, "defect_#{defect.tr(' ', '_')}.csv")
  payload = case defect
            when "html page"
              body = "<html><body>synthetic</body></html>\r\n"
              File.binwrite(path, body)
              body
            when "missing code column"
              body = rows_to_payload([ "Tribe,Active Flag", "Synthetic Tribe Alpha,Active" ])
              File.binwrite(path, body)
              body
            when "duplicate code"
              write_scb_crlf(path, TRIBE_VALID_ROWS + [ "901,Synthetic Tribe Dup,Active" ])
            when "short row"
              write_scb_crlf(path, TRIBE_VALID_ROWS + [ "905,Synthetic Tribe Epsilon" ])
            else
              raise "unknown SCB defect #{defect.inspect}"
            end
  @scb_table_path = path
  @scb_table_payload = payload
end

Given("the SCB terminology server accepts CodeSystem PUT requests") do
  server = scb_server
  server.on_request do |req|
    case req[:method]
    when "GET"
      StubTerminologyServer.http_response(200, { "resourceType" => "Bundle", "entry" => [] })
    when "PUT"
      StubTerminologyServer.http_response(201, JSON.parse(req[:body]))
    else
      StubTerminologyServer.http_response(405, { "error" => "method" })
    end
  end
end

Given("the SCB terminology server already holds the same tribe CodeSystem version") do
  path = scb_table_path
  payload = scb_table_payload
  version = sha256_hex(payload)
  parse_result = Corvid::Terminology::ScbTableParser.parse(path, table: "tribe", loaded_at: LOADED_AT)
  concepts = parse_result.code_system.fetch("concept")
  server = scb_server
  server.on_request do |req|
    assert_equal "GET", req[:method]
    body = {
      "resourceType" => "Bundle",
      "entry" => [
        {
          "resource" => {
            "resourceType" => "CodeSystem",
            "url" => TRIBE_URL,
            "version" => version,
            "concept" => concepts
          }
        }
      ]
    }
    StubTerminologyServer.http_response(200, body)
  end
end

Given("the SCB terminology server answers CodeSystem PUT with HTTP 500") do
  server = scb_server
  server.on_request do |req|
    case req[:method]
    when "GET"
      StubTerminologyServer.http_response(200, { "resourceType" => "Bundle", "entry" => [] })
    when "PUT"
      StubTerminologyServer.http_response(500, { "resourceType" => "OperationOutcome" })
    end
  end
end

When("I run corvid terminology load for table {string}") do |table|
  path = scb_table_path
  env = { "RAILS_ENV" => "test" }
  command = [
    "bundle", "exec", "rake", "#{TASK_NAME}[#{path},#{table}]"
  ]
  dummy_root = Corvid::Engine.root.join("test/dummy").to_s
  @scb_load_output, err, status = Open3.capture3(env, *command, chdir: dummy_root)
  @scb_load_output = @scb_load_output + err
  @scb_load_status = status.exitstatus
end

Then("the SCB load exits successfully") do
  assert_equal 0, @scb_load_status, "output:\n#{scb_load_output}"
end

Then("the SCB load exits with failure") do
  refute_equal 0, @scb_load_status, "expected failure, output:\n#{scb_load_output}"
end

Then("the SCB load report shows table {string} with {int} source rows {int} loaded concepts and {int} rejected rows") do |table, source, loaded, rejected|
  out = scb_load_output
  assert_includes out, "table: #{table}"
  assert_includes out, "source rows: #{source}"
  assert_includes out, "loaded concepts: #{loaded}"
  assert_includes out, "rejected rows: #{rejected}"
end

Then("the SCB load result is {string}") do |expected|
  assert_includes scb_load_output, "result: #{expected}"
end

Then("the terminology server received an SCB CodeSystem with {int} concepts and {int} retired concept") do |count, retired_count|
  put_reqs = scb_requests.select { |r| r[:method] == "PUT" }
  assert_equal 1, put_reqs.size
  body = JSON.parse(put_reqs.first[:body])
  assert_equal count, body.fetch("concept").size
  retired = body.fetch("concept").count do |c|
    c.fetch("property").any? { |p| p["valueCode"] == "retired" }
  end
  assert_equal retired_count, retired
end

Then("the published SCB CodeSystem version is the file SHA-256") do
  put_reqs = scb_requests.select { |r| r[:method] == "PUT" }
  body = JSON.parse(put_reqs.first[:body])
  assert_equal sha256_hex(scb_table_payload), body["version"]
end

Then("the terminology server received no SCB CodeSystem PUT request") do
  put_reqs = scb_requests.select { |r| r[:method] == "PUT" }
  assert_empty put_reqs
end

Then('the SCB load report mentions refusal {string}') do |reason|
  out = scb_load_output
  case reason
  when "html_page"
    assert_includes out, "refused: html_page"
  when "missing_column"
    assert_includes out, "refused: missing_column"
  when "duplicate_code"
    assert_includes out, "rejected rows: 1"
    assert_match(/line \d+: duplicate_code/, out)
  when "field_count"
    assert_includes out, "rejected rows: 1"
    assert_match(/line \d+: field_count/, out)
  else
    flunk "unknown refusal reason #{reason.inspect}"
  end
end

Then("the terminology server received no HTTP requests for SCB load") do
  assert_empty scb_requests
end

Then("the SCB load report shows loaded concepts {int}") do |count|
  assert_includes scb_load_output, "loaded concepts: #{count}"
end