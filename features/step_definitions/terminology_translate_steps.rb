# frozen_string_literal: true

require_relative "../../test/support/stub_terminology_server"

module TerminologyTranslateSteps
  IHS_SYSTEM = "http://example.org/fhir/CodeSystem/synthetic-ihs"
  SNOMED_SYSTEM = "http://snomed.info/sct"

  def terminology_translate_saved_config
    @terminology_translate_saved_config ||= {}
  end

  def restore_terminology_translate_config!
    saved = terminology_translate_saved_config
    return if saved.empty?

    Corvid.configure do |c|
      c.terminology_translate_url = saved[:url]
      c.terminology_translate_timeout = saved[:timeout]
    end
    terminology_translate_saved_config.clear
  end

  def save_terminology_translate_config!
    config = Corvid.configuration
    terminology_translate_saved_config[:url] = config.terminology_translate_url
    terminology_translate_saved_config[:timeout] = config.terminology_translate_timeout
  end

  def stop_terminology_translate_server!
    @terminology_translate_server&.stop
    @terminology_translate_server = nil
  end
end

World(TerminologyTranslateSteps)

Before("@terminology_translate") do
  save_terminology_translate_config!
end

After("@terminology_translate") do
  stop_terminology_translate_server!
  restore_terminology_translate_config!
  @last_translation = nil
end

Given("a stub FHIR terminology translate server") do
  stop_terminology_translate_server!
  @terminology_translate_server = StubTerminologyServer.start do |_req|
    StubTerminologyServer.http_response(404, '{"error":"unset handler"}')
  end
  Corvid.configure do |c|
    c.terminology_translate_url = @terminology_translate_server.base_url
    c.terminology_translate_timeout = 10
  end
end

Given("the terminology translate server maps IHS {word} to SNOMED {word} as {word}") do |ihs_code, snomed_code, equivalence|
  server = @terminology_translate_server
  raise "stub server missing" unless server

  server.on_request do |req|
    assert_equal "GET", req[:method]
    assert req[:path].end_with?(StubTerminologyServer::TRANSLATE_PATH)
    body = StubTerminologyServer.parameters_resource(
      result: true,
      matches: [
        { equivalence: equivalence, system: TerminologyTranslateSteps::SNOMED_SYSTEM, code: snomed_code }
      ]
    )
    StubTerminologyServer.http_response(200, body)
  end
end

Given("the terminology translate server maps SNOMED {word} to IHS {word} as {word} when reversed") do |snomed_code, ihs_code, equivalence|
  server = @terminology_translate_server
  server.on_request do |req|
    assert_equal "true", req[:query]["reverse"]
    assert_equal snomed_code, req[:query]["code"]
    body = StubTerminologyServer.parameters_resource(
      result: true,
      matches: [
        { equivalence: equivalence, system: TerminologyTranslateSteps::IHS_SYSTEM, code: ihs_code }
      ]
    )
    StubTerminologyServer.http_response(200, body)
  end
end

Given("the terminology translate server reports no mapping for IHS {word}") do |_code|
  @terminology_translate_server.on_request do |_req|
    body = StubTerminologyServer.parameters_resource(result: false)
    StubTerminologyServer.http_response(200, body)
  end
end

Given(/^terminology translate is (.+)$/) do |condition|
  case condition
  when "not configured"
    Corvid.configure { |c| c.terminology_translate_url = nil }
  when "timing out"
    @terminology_translate_server.hang_after_accept!
    Corvid.configure { |c| c.terminology_translate_timeout = 0.2 }
  when "returning HTTP 500"
    @terminology_translate_server.on_request do |_req|
      body = StubTerminologyServer.parameters_resource(result: false)
      StubTerminologyServer.http_response(500, body)
    end
  when "missing result boolean"
    @terminology_translate_server.on_request do |_req|
      body = { "resourceType" => "Parameters", "parameter" => [] }
      StubTerminologyServer.http_response(200, body)
    end
  else
    raise "Unknown terminology translate condition: #{condition.inspect}"
  end
end

When("I translate code {string} from the synthetic IHS system toward SNOMED CT") do |code|
  @last_translation = Corvid::Terminology::Translator.new.translate(
    code: code,
    system: TerminologyTranslateSteps::IHS_SYSTEM,
    target_system: TerminologyTranslateSteps::SNOMED_SYSTEM
  )
end

When("I reverse-translate code {string} from SNOMED CT toward the synthetic IHS system") do |code|
  @last_translation = Corvid::Terminology::Translator.new.translate(
    code: code,
    system: TerminologyTranslateSteps::SNOMED_SYSTEM,
    target_system: TerminologyTranslateSteps::IHS_SYSTEM,
    reverse: true
  )
end

Then("the translation is matched") do
  assert @last_translation.matched?, "expected matched, got #{@last_translation.status.inspect}"
  refute @last_translation.could_not_determine?
end

Then("the translation is a no-match") do
  assert @last_translation.no_match?, "expected no_match, got #{@last_translation.status.inspect}"
end

Then("the translation could not be determined") do
  assert @last_translation.could_not_determine?,
         "expected could_not_determine, got #{@last_translation.status.inspect}"
end

Then("the translation target is {string}") do |expected|
  assert_equal expected, @last_translation.target
end

Then("the translation equivalence is {string}") do |expected|
  assert_equal expected, @last_translation.equivalence
end

Then("there is no translation target") do
  assert_nil @last_translation.target
  assert_nil @last_translation.equivalence
end

Then("the translation reason is {word}") do |reason|
  assert_equal reason.to_sym, @last_translation.reason
end
