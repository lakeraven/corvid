# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::PrcCodeSystemsTest < ActiveSupport::TestCase
  AUTHORIZATION_STATUS_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-chs-approval-status"
  MEDICAL_PRIORITY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-prc-medical-priority"
  IHS_ELIGIBILITY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-service-eligibility"
  IHS_BENEFICIARY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-beneficiary-classification"
  AUTHORIZATION_STATUS_SOURCES = [
    "https://www.ihs.gov/rpms/packagedocs/BMC/bmc_040t.pdf",
    "https://www.ihs.gov/RPMS/PackageDocs/BMC/bmc_040u.pdf"
  ].freeze
  MEDICAL_PRIORITY_SOURCES = [
    "https://www.ihs.gov/sites/prc/themes/responsive2017/display_objects/documents/PRC_Medical_Priorities.pdf"
  ].freeze
  STATUS_PROPERTY_CODES = %w[status inactive].freeze

  AUTHORIZATION_STATUS_CONCEPTS = [
    [ "P", "PENDING" ],
    [ "A", "APPROVED" ],
    [ "D", "DENIED" ]
  ].freeze

  MEDICAL_PRIORITY_CONCEPTS = [
    [ "1", "CORE (Priority 1): Essential" ],
    [ "2", "INTERMEDIATE (Priority 2): Necessary" ],
    [ "3", "ELECTIVE (Priority 3): Justifiable" ],
    [ "4", "Excluded Services (Priority 4)" ]
  ].freeze

  EXPECTED = {
    AUTHORIZATION_STATUS_URL => {
      name: "IHSCHSApprovalStatus",
      title: "IHS CHS Approval Status Codes",
      sources: AUTHORIZATION_STATUS_SOURCES,
      description_text: %w[90001 1112],
      concepts: AUTHORIZATION_STATUS_CONCEPTS
    },
    MEDICAL_PRIORITY_URL => {
      name: "IHSPRCMedicalPriority",
      title: "IHS PRC Medical Priority Levels",
      sources: MEDICAL_PRIORITY_SOURCES,
      description_text: [],
      concepts: MEDICAL_PRIORITY_CONCEPTS
    }
  }.freeze

  def prc
    Corvid::Terminology::PrcCodeSystems
  end

  teardown do
    Corvid.reset_configuration!
  end

  # --- constants and resources -------------------------------------------

  test "url constants are the published canonical urls" do
    assert_equal AUTHORIZATION_STATUS_URL, prc::AUTHORIZATION_STATUS_URL
    assert_equal MEDICAL_PRIORITY_URL, prc::MEDICAL_PRIORITY_URL
  end

  test "resources returns the authorization status and medical priority systems, status first" do
    resources = prc.resources
    assert_equal 2, resources.size
    assert_equal [ AUTHORIZATION_STATUS_URL, MEDICAL_PRIORITY_URL ], resources.map { |r| r["url"] }
    resources.each { |r| assert_kind_of Hash, r }
  end

  test "each resource carries the required CodeSystem metadata" do
    EXPECTED.each do |url, expected|
      resource = prc.resource(url)
      refute_nil resource, url
      assert_equal "CodeSystem", resource["resourceType"]
      assert_equal url, resource["url"]
      assert_equal "1.0.0", resource["version"]
      assert_equal "active", resource["status"]
      assert_equal "complete", resource["content"]
      assert_equal true, resource["caseSensitive"]
      assert_equal false, resource["experimental"]
      assert_equal expected[:name], resource["name"]
      assert_equal expected[:title], resource["title"]
      assert_kind_of String, resource["publisher"]
      refute_empty resource["publisher"].strip
      assert_kind_of String, resource["description"]
      refute_empty resource["description"].strip
      expected[:sources].each { |source| assert_includes resource["description"], source, url }
      expected[:description_text].each { |text| assert_includes resource["description"], text, url }
    end
  end

  # The public IHS source documents have no status column, so status is not asserted.
  test "neither resource declares a status or inactive property" do
    EXPECTED.each_key do |url|
      properties = Array(prc.resource(url)["property"])
      declared = properties.select { |p| STATUS_PROPERTY_CODES.include?(p["code"]) }
      assert_empty declared, url
    end
  end

  test "authorization status codes and displays are exactly the published table in order" do
    assert_equal AUTHORIZATION_STATUS_CONCEPTS, concept_pairs(prc.resource(AUTHORIZATION_STATUS_URL))
    assert_equal 3, AUTHORIZATION_STATUS_CONCEPTS.size
  end

  test "medical priority codes and displays are exactly the published levels in order" do
    assert_equal MEDICAL_PRIORITY_CONCEPTS, concept_pairs(prc.resource(MEDICAL_PRIORITY_URL))
    assert_equal 4, MEDICAL_PRIORITY_CONCEPTS.size
  end

  test "medical priority has no category codes A through D" do
    codes = concept_pairs(prc.resource(MEDICAL_PRIORITY_URL)).map(&:first)
    %w[A B C D].each { |code| refute_includes codes, code }
  end

  test "count equals the number of concepts and codes are unique" do
    EXPECTED.each do |url, expected|
      resource = prc.resource(url)
      concepts = resource["concept"]
      assert_equal expected[:concepts].size, resource["count"], url
      assert_equal concepts.size, resource["count"], url
      codes = concepts.map { |c| c["code"] }
      assert_equal codes.uniq, codes, url
    end
  end

  test "every concept has a non-blank code and display and no asserted status" do
    EXPECTED.each_key do |url|
      prc.resource(url)["concept"].each do |concept|
        assert_kind_of String, concept["code"]
        refute_empty concept["code"].strip
        assert_kind_of String, concept["display"]
        refute_empty concept["display"].strip
        statuses = Array(concept["property"]).select { |p| STATUS_PROPERTY_CODES.include?(p["code"]) }
        assert_empty statuses, "#{url} #{concept['code']}"
      end
    end
  end

  test "concepts are flat: no nested concepts" do
    EXPECTED.each_key do |url|
      prc.resource(url)["concept"].each do |concept|
        assert_nil concept["concept"], "#{url} #{concept['code']}"
      end
    end
  end

  # --- fresh copies ------------------------------------------------------

  test "resources returns fresh copies on each call" do
    first = prc.resources
    first[0]["url"] = "mutated"
    first[0]["concept"] << { "code" => "Z", "display" => "Injected" }
    first[1]["concept"].first["display"] = "Mutated display"
    first.clear

    again = prc.resources
    assert_equal [ AUTHORIZATION_STATUS_URL, MEDICAL_PRIORITY_URL ], again.map { |r| r["url"] }
    assert_equal AUTHORIZATION_STATUS_CONCEPTS, concept_pairs(again[0])
    assert_equal MEDICAL_PRIORITY_CONCEPTS, concept_pairs(again[1])
  end

  test "resource returns a fresh copy on each call" do
    first = prc.resource(MEDICAL_PRIORITY_URL)
    first["concept"].first["display"] = "Mutated display"
    first["concept"] << { "code" => "5", "display" => "Injected" }
    first["version"] = "9.9.9"

    again = prc.resource(MEDICAL_PRIORITY_URL)
    assert_equal "1.0.0", again["version"]
    assert_equal MEDICAL_PRIORITY_CONCEPTS, concept_pairs(again)
    assert_equal MEDICAL_PRIORITY_CONCEPTS, concept_pairs(prc.resources.last)
  end

  test "resource returns nil for any other url" do
    assert_nil prc.resource(nil)
    assert_nil prc.resource("")
    assert_nil prc.resource("   ")
    assert_nil prc.resource("https://lakeraven.com/fhir/CodeSystem/unknown")
    assert_nil prc.resource(AUTHORIZATION_STATUS_URL.upcase)
    assert_nil prc.resource(MEDICAL_PRIORITY_URL.upcase)
    assert_nil prc.resource("#{AUTHORIZATION_STATUS_URL}|1.0.0")
    assert_nil prc.resource("#{MEDICAL_PRIORITY_URL}|1.0.0")
    assert_nil prc.resource(IHS_ELIGIBILITY_URL)
    assert_nil prc.resource(IHS_BENEFICIARY_URL)
  end

  # --- CodeSystem round trip ---------------------------------------------

  test "code_systems builds complete CodeSystems whose concept status is unknown" do
    systems = prc.code_systems
    assert_equal [ AUTHORIZATION_STATUS_URL, MEDICAL_PRIORITY_URL ], systems.map(&:url)
    systems.each do |system|
      assert_kind_of Corvid::Terminology::CodeSystem, system
      assert_equal "1.0.0", system.version
      assert system.complete?, system.url
      expected = EXPECTED.fetch(system.url)[:concepts]
      assert_equal expected.size, system.all_concepts.size
      expected.each do |code, display|
        concept = system.concept(code)
        refute_nil concept, "#{system.url} #{code}"
        assert_equal code, concept.code
        assert_equal display, concept.display
        assert_nil concept.active, "#{system.url} #{code} status must be unknown, not active"
      end
    end
  end

  # --- registry ----------------------------------------------------------

  test "register adds both systems to the given registry and returns it" do
    registry = Corvid::Terminology::Registry.new
    assert_same registry, prc.register(registry)

    status = registry.resolve(AUTHORIZATION_STATUS_URL)
    assert_equal AUTHORIZATION_STATUS_URL, status.url
    assert_equal "APPROVED", status.concept("A").display

    priority = registry.resolve(MEDICAL_PRIORITY_URL, "1.0.0")
    assert_equal MEDICAL_PRIORITY_URL, priority.url
    assert_equal "1.0.0", priority.version
    assert_equal "CORE (Priority 1): Essential", priority.concept("1").display
  end

  test "register is atomic when the medical priority system is already registered" do
    registry = Corvid::Terminology::Registry.new
    registry.register(prc.code_systems.last)

    error = assert_raises(ArgumentError) { prc.register(registry) }
    assert_includes error.message, MEDICAL_PRIORITY_URL
    assert_unknown_system(registry, AUTHORIZATION_STATUS_URL)
  end

  test "register is atomic when the authorization status system is already registered" do
    registry = Corvid::Terminology::Registry.new
    registry.register(prc.code_systems.first)

    error = assert_raises(ArgumentError) { prc.register(registry) }
    assert_includes error.message, AUTHORIZATION_STATUS_URL
    assert_unknown_system(registry, MEDICAL_PRIORITY_URL)
  end

  test "register twice raises and leaves the registry as it was" do
    registry = prc.register(Corvid::Terminology::Registry.new)
    assert_raises(ArgumentError) { prc.register(registry) }
    assert_equal "APPROVED", registry.resolve(AUTHORIZATION_STATUS_URL).concept("A").display
    assert_equal "Excluded Services (Priority 4)", registry.resolve(MEDICAL_PRIORITY_URL).concept("4").display
  end

  test "IHS and PRC code systems register side by side in one registry" do
    registry = Corvid::Terminology::Registry.new
    Corvid::Terminology::IhsCodeSystems.register(registry)
    assert_same registry, prc.register(registry)

    assert_equal "CHS & Direct", registry.resolve(IHS_ELIGIBILITY_URL).concept("C").display
    assert_equal "Indian or Alaskan Native", registry.resolve(IHS_BENEFICIARY_URL).concept("01").display
    assert_equal "DENIED", registry.resolve(AUTHORIZATION_STATUS_URL).concept("D").display
    assert_equal "ELECTIVE (Priority 3): Justifiable", registry.resolve(MEDICAL_PRIORITY_URL).concept("3").display
  end

  test "activeOnly expansion fails closed because concept status is unknown" do
    registry = prc.register(Corvid::Terminology::Registry.new)
    expander = Corvid::Terminology::Expander.new(registry: registry)
    [ AUTHORIZATION_STATUS_URL, MEDICAL_PRIORITY_URL ].each do |url|
      error = assert_raises(Corvid::Terminology::ExpansionError, url) do
        expander.expand(whole_system_value_set(url), active_only: true)
      end
      assert_equal :concept_status_unknown, error.reason, url
    end
  end

  test "plain expansion of the whole medical priority system has total 4" do
    registry = prc.register(Corvid::Terminology::Registry.new)
    expander = Corvid::Terminology::Expander.new(registry: registry)
    expansion = expander.expand(whole_system_value_set(MEDICAL_PRIORITY_URL)).fetch("expansion")
    assert_equal 4, expansion.fetch("total")
    codes = expansion.fetch("contains").map { |c| c["code"] }
    assert_equal MEDICAL_PRIORITY_CONCEPTS.map(&:first).sort, codes.sort
  end

  test "register does not touch the default configuration registry" do
    Corvid.reset_configuration!
    prc.register(Corvid::Terminology::Registry.new)
    assert_default_registry_lacks_prc
  end

  test "loading the engine leaves the default registry without the PRC systems" do
    Corvid.reset_configuration!
    assert_default_registry_lacks_prc
  end

  # --- lookup: found -----------------------------------------------------

  test "lookup of every known code is found with its display" do
    EXPECTED.each do |url, expected|
      expected[:concepts].each do |code, display|
        result = prc.lookup(url, code)
        assert_kind_of Corvid::Terminology::IhsCodeSystems::LookupResult, result
        assert result.found?, "#{url} #{code}"
        assert_equal url, result.system
        assert_equal code, result.code
        assert_equal display, result.display
        assert_nil result.reason
        assert_equal :found, result.determination
      end
    end
  end

  test "DENIED is a found code, not a determination" do
    result = prc.lookup(AUTHORIZATION_STATUS_URL, "D")
    assert result.found?
    assert_equal "DENIED", result.display
    assert_nil result.reason
    assert_equal :found, result.determination
  end

  test "Excluded Services is a found code, not a determination" do
    result = prc.lookup(MEDICAL_PRIORITY_URL, "4")
    assert result.found?
    assert_equal "Excluded Services (Priority 4)", result.display
    assert_nil result.reason
    assert_equal :found, result.determination
  end

  # --- lookup: could not determine ---------------------------------------

  test "lookup of an unknown authorization status code could not determine" do
    [ "X", "C", "p", "a", "d", " A", "A ", "AP", "APPROVED", "PENDING", "1" ].each do |code|
      assert_not_found prc.lookup(AUTHORIZATION_STATUS_URL, code), :unknown_code, code.inspect
    end
  end

  test "lookup of an unknown medical priority code could not determine" do
    [ "0", "5", "01", "1A", "I", "IV", " 1", "1 ", "A", "B", "C", "D", "CORE" ].each do |code|
      assert_not_found prc.lookup(MEDICAL_PRIORITY_URL, code), :unknown_code, code.inspect
    end
  end

  test "codes are matched exactly across systems" do
    assert_not_found prc.lookup(AUTHORIZATION_STATUS_URL, "1"), :unknown_code, "1"
    assert_not_found prc.lookup(MEDICAL_PRIORITY_URL, "A"), :unknown_code, "A"
  end

  test "lookup of a non-String code is never coerced" do
    [ 1, 1.0, 4, :"1", :A, :D, [ "1" ], [ "A" ], { "code" => "1" }, { "code" => "A" } ].each do |code|
      assert_not_found prc.lookup(AUTHORIZATION_STATUS_URL, code), :unknown_code, code.inspect
      assert_not_found prc.lookup(MEDICAL_PRIORITY_URL, code), :unknown_code, code.inspect
    end
  end

  test "lookup of a missing code could not determine" do
    [ nil, "", " ", "\t\n" ].each do |code|
      assert_not_found prc.lookup(AUTHORIZATION_STATUS_URL, code), :missing_code, code.inspect
      assert_not_found prc.lookup(MEDICAL_PRIORITY_URL, code), :missing_code, code.inspect
    end
  end

  test "lookup in an unknown, nil or blank system could not determine" do
    systems = [
      nil, "", "  ",
      "https://lakeraven.com/fhir/CodeSystem/unknown",
      AUTHORIZATION_STATUS_URL.upcase,
      MEDICAL_PRIORITY_URL.upcase,
      "#{AUTHORIZATION_STATUS_URL}|1.0.0",
      "#{MEDICAL_PRIORITY_URL}|1.0.0",
      IHS_ELIGIBILITY_URL,
      IHS_BENEFICIARY_URL,
      "http://snomed.info/sct"
    ]
    systems.each do |system|
      assert_not_found prc.lookup(system, "A"), :unknown_system, system.inspect
      assert_not_found prc.lookup(system, "1"), :unknown_system, system.inspect
    end
  end

  test "lookup never returns determined_no" do
    cases = [
      [ AUTHORIZATION_STATUS_URL, "D" ], [ AUTHORIZATION_STATUS_URL, "X" ],
      [ AUTHORIZATION_STATUS_URL, nil ], [ MEDICAL_PRIORITY_URL, "4" ],
      [ MEDICAL_PRIORITY_URL, "5" ], [ MEDICAL_PRIORITY_URL, 1 ],
      [ nil, "D" ], [ IHS_ELIGIBILITY_URL, "C" ]
    ]
    cases.each do |system, code|
      refute_equal :determined_no, prc.lookup(system, code).determination, "#{system.inspect} #{code.inspect}"
    end
  end

  test "slice 1 IHS lookups are unaffected" do
    result = Corvid::Terminology::IhsCodeSystems.lookup(IHS_ELIGIBILITY_URL, "C")
    assert result.found?
    assert_equal "CHS & Direct", result.display
    refute Corvid::Terminology::IhsCodeSystems.lookup(AUTHORIZATION_STATUS_URL, "A").found?
    assert_nil Corvid::Terminology::IhsCodeSystems.resource(MEDICAL_PRIORITY_URL)
  end

  private

  def whole_system_value_set(url)
    { "resourceType" => "ValueSet", "compose" => { "include" => [ { "system" => url } ] } }
  end

  def concept_pairs(resource)
    resource.fetch("concept").map { |c| [ c["code"], c["display"] ] }
  end

  def assert_not_found(result, reason, label)
    assert_kind_of Corvid::Terminology::IhsCodeSystems::LookupResult, result
    refute result.found?, "expected not found for #{label}"
    assert_nil result.display, "display must be nil for #{label}"
    assert_equal reason, result.reason, "reason for #{label}"
    assert_equal :could_not_determine, result.determination, "determination for #{label}"
  end

  def assert_unknown_system(registry, url)
    error = assert_raises(Corvid::Terminology::ExpansionError, url) { registry.resolve(url) }
    assert_equal :unknown_code_system, error.reason, url
  end

  def assert_default_registry_lacks_prc
    registry = Corvid.configuration.terminology_registry
    [ AUTHORIZATION_STATUS_URL, MEDICAL_PRIORITY_URL ].each do |url|
      assert_unknown_system(registry, url)
    end
  end
end
