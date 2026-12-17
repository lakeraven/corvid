# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::RegistryTest < ActiveSupport::TestCase
  FIXTURES = File.expand_path("../../fixtures/terminology", __dir__)

  setup do
    @registry = Corvid::Terminology::Registry.new
    @snomed = Corvid::Terminology::CodeSystem.from_fhir(
      JSON.parse(File.read(File.join(FIXTURES, "snomed_fixture.json")))
    )
    @loinc = Corvid::Terminology::CodeSystem.from_fhir(
      JSON.parse(File.read(File.join(FIXTURES, "loinc_fixture.json")))
    )
  end

  test "configuration terminology_registry defaults to empty registry" do
    Corvid.reset_configuration!
    registry = Corvid.configuration.terminology_registry
    assert_instance_of Corvid::Terminology::Registry, registry
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      registry.resolve("http://example.org/unknown")
    end
    assert_equal :unknown_code_system, error.reason
  end

  test "register and resolve single version without version argument" do
    @registry.register(@snomed)
    resolved = @registry.resolve("http://snomed.info/sct")
    assert_same @snomed, resolved
  end

  test "duplicate url and version registration raises ArgumentError" do
    @registry.register(@snomed)
    assert_raises(ArgumentError) { @registry.register(@snomed) }
  end

  test "resolve unknown url raises unknown_code_system" do
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @registry.resolve("http://example.org/missing")
    end
    assert_equal :unknown_code_system, error.reason
  end

  test "resolve with unknown version raises unknown_code_system_version" do
    @registry.register(@snomed)
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @registry.resolve("http://snomed.info/sct", "http://snomed.info/sct/bad/version")
    end
    assert_equal :unknown_code_system_version, error.reason
  end

  test "resolve without version when multiple registered raises ambiguous_code_system_version" do
    @registry.register(@snomed)
    snomed_alt_hash = JSON.parse(File.read(File.join(FIXTURES, "snomed_fixture.json")))
    snomed_alt_hash["version"] = "http://snomed.info/sct/900000000000207008/version/20260101"
    other = Corvid::Terminology::CodeSystem.from_fhir(snomed_alt_hash)
    @registry.register(other)
    error = assert_raises(Corvid::Terminology::ExpansionError) do
      @registry.resolve("http://snomed.info/sct")
    end
    assert_equal :ambiguous_code_system_version, error.reason
  end

  test "resolve with explicit version returns matching CodeSystem" do
    @registry.register(@snomed)
    @registry.register(@loinc)
    resolved = @registry.resolve("http://loinc.org", "2.77")
    assert_same @loinc, resolved
  end
end
