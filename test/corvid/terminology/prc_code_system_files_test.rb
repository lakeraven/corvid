# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::PrcCodeSystemFilesTest < ActiveSupport::TestCase
  DIR = File.expand_path("../../../lib/corvid/terminology/code_systems", __dir__)
  FILES = {
    "ihs-chs-approval-status.json" => "https://lakeraven.com/fhir/CodeSystem/ihs-chs-approval-status",
    "ihs-prc-medical-priority.json" => "https://lakeraven.com/fhir/CodeSystem/ihs-prc-medical-priority"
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
      assert system.complete?
    end
  end

  test "shipped JSON files match what PrcCodeSystems.resource returns" do
    FILES.each do |filename, url|
      path = File.join(DIR, filename)
      assert File.file?(path), "missing #{path}"
      hash = JSON.parse(File.read(path))
      assert_equal hash, Corvid::Terminology::PrcCodeSystems.resource(url)
    end
  end
end
