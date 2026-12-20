# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::IhsSiteCodeSystemFilesTest < ActiveSupport::TestCase
  DIR = File.expand_path("../../../lib/corvid/terminology/code_systems", __dir__)
  FILES = {
    "ihs-service-unit.json" => "https://lakeraven.com/fhir/CodeSystem/ihs-service-unit",
    "ihs-community.json" => "https://lakeraven.com/fhir/CodeSystem/ihs-community",
    "ihs-health-record-category.json" => "https://lakeraven.com/fhir/CodeSystem/ihs-health-record-category"
  }.freeze

  test "shipped JSON files parse and CodeSystem.from_fhir accepts them unchanged" do
    FILES.each do |filename, url|
      path = File.join(DIR, filename)
      assert File.file?(path), "missing #{path}"
      hash = JSON.parse(File.read(path))
      before = Marshal.load(Marshal.dump(hash))
      system = Corvid::Terminology::CodeSystem.from_fhir(hash)
      assert_equal before, hash, "from_fhir must not change #{filename}"
      assert_equal url, system.url
      assert_equal "1.0.0", system.version
      assert_equal "not-present", system.content
      refute system.complete?
      assert_empty system.all_concepts
    end
  end

  test "shipped JSON files match what IhsSiteCodeSystems.resource returns" do
    FILES.each do |filename, url|
      path = File.join(DIR, filename)
      assert File.file?(path), "missing #{path}"
      hash = JSON.parse(File.read(path))
      assert_equal hash, Corvid::Terminology::IhsSiteCodeSystems.resource(url)
    end
  end
end
