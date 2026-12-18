# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::IhsCodeSystemsTest < ActiveSupport::TestCase
  ELIGIBILITY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-service-eligibility"
  BENEFICIARY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-beneficiary-classification"
  ELIGIBILITY_SOURCE = "https://www.ihs.gov/scb/oit-standard-code-set-tables/service-eligibility-codes/"
  BENEFICIARY_SOURCE = "https://www.ihs.gov/scb/standard-code-book-tables/classification-beneficiary/"
  STATUS_PROPERTY_CODES = %w[status inactive].freeze

  ELIGIBILITY_CONCEPTS = [
    [ "C", "CHS & Direct" ],
    [ "D", "Direct Only" ],
    [ "I", "Ineligible" ],
    [ "P", "Pending Verification" ]
  ].freeze

  BENEFICIARY_CONCEPTS = [
    [ "01", "Indian or Alaskan Native" ],
    [ "02", "PHS Field Employees" ],
    [ "03", "PHS Commissioned Officer" ],
    [ "04", "PHS Commissioned Officer Dependent" ],
    [ "05", "BEC Beneficiary" ],
    [ "06", "Non-Indian (Emergency Case)" ],
    [ "07", "VISTA" ],
    [ "08", "Other" ],
    [ "09", "Military" ],
    [ "10", "Retired" ],
    [ "11", "FEDERAL EMPLOYEE (NON-PHS)" ],
    [ "12", "COAST GUARD" ],
    [ "13", "COAST GUARD DEPENDENTS" ],
    [ "14", "AMERICAN SEAMEN" ],
    [ "15", "FOREIGN SEAMEN" ],
    [ "16", "IMMIGRATION DETAINEE" ],
    [ "17", "NATIONAL GUARD" ],
    [ "18", "NON-INDIAN ELECTIVE" ],
    [ "19", "NOAA PERSONNEL" ],
    [ "20", "NOAA PERSONNEL DEPENDENT" ],
    [ "21", "SPECIAL DUTY" ],
    [ "22", "Alaska Handicapped Children's Program Applicants" ],
    [ "23", "Military Active Duty Personnel Dependents" ],
    [ "24", "Military Retired Personnel Dependents" ],
    [ "27", "U. S. Coast Guard Retired Personnel" ],
    [ "28", "U. S. Coast Guard Retired Personnel Dependents" ],
    [ "29", "U. S. Military Academy Candidates" ],
    [ "30", "U. S. PHS Retired Commissioned Officers" ],
    [ "31", "U. S. PHS Retired Commissioned Officers Dependents" ],
    [ "32", "NON-INDIAN DEPENDENT" ],
    [ "33", "NON-INDIAN (FEE CHARGED)" ]
  ].freeze

  EXPECTED = {
    ELIGIBILITY_URL => {
      name: "IHSServiceEligibility",
      title: "IHS Service Eligibility Codes",
      source: ELIGIBILITY_SOURCE,
      concepts: ELIGIBILITY_CONCEPTS
    },
    BENEFICIARY_URL => {
      name: "IHSBeneficiaryClassification",
      title: "IHS Classification (Beneficiary) Codes",
      source: BENEFICIARY_SOURCE,
      concepts: BENEFICIARY_CONCEPTS
    }
  }.freeze

  def ihs
    Corvid::Terminology::IhsCodeSystems
  end

  teardown do
    Corvid.reset_configuration!
  end

  # --- constants and resources -------------------------------------------

  test "url constants are the published canonical urls" do
    assert_equal ELIGIBILITY_URL, ihs::ELIGIBILITY_URL
    assert_equal BENEFICIARY_URL, ihs::BENEFICIARY_URL
  end

  test "resources returns the eligibility and beneficiary code systems, eligibility first" do
    resources = ihs.resources
    assert_equal 2, resources.size
    assert_equal [ ELIGIBILITY_URL, BENEFICIARY_URL ], resources.map { |r| r["url"] }
    resources.each { |r| assert_kind_of Hash, r }
  end

  test "each resource carries the required CodeSystem metadata" do
    EXPECTED.each do |url, expected|
      resource = ihs.resource(url)
      refute_nil resource, url
      assert_equal "CodeSystem", resource["resourceType"]
      assert_equal url, resource["url"]
      assert_equal "1.0.0", resource["version"]
      assert_equal "active", resource["status"]
      assert_equal "complete", resource["content"]
      assert_equal true, resource["caseSensitive"]
      assert_equal expected[:name], resource["name"]
      assert_equal expected[:title], resource["title"]
      assert_kind_of String, resource["publisher"]
      refute_empty resource["publisher"].strip
      assert_kind_of String, resource["description"]
      refute_empty resource["description"].strip
      assert_includes resource["description"], expected[:source]
    end
  end

  # Neither public IHS source table has a status column, so status is not asserted.
  test "neither resource declares a status or inactive property" do
    EXPECTED.each_key do |url|
      properties = Array(ihs.resource(url)["property"])
      declared = properties.select { |p| STATUS_PROPERTY_CODES.include?(p["code"]) }
      assert_empty declared, url
    end
  end

  test "eligibility codes and displays are exactly the published table in order" do
    assert_equal ELIGIBILITY_CONCEPTS, concept_pairs(ihs.resource(ELIGIBILITY_URL))
  end

  test "beneficiary codes and displays are exactly the published table in order" do
    assert_equal BENEFICIARY_CONCEPTS, concept_pairs(ihs.resource(BENEFICIARY_URL))
    assert_equal 31, BENEFICIARY_CONCEPTS.size
  end

  test "beneficiary table has no codes 25 or 26" do
    codes = concept_pairs(ihs.resource(BENEFICIARY_URL)).map(&:first)
    refute_includes codes, "25"
    refute_includes codes, "26"
  end

  test "count equals the number of concepts and codes are unique" do
    EXPECTED.each do |url, expected|
      resource = ihs.resource(url)
      concepts = resource["concept"]
      assert_equal expected[:concepts].size, resource["count"], url
      assert_equal concepts.size, resource["count"], url
      codes = concepts.map { |c| c["code"] }
      assert_equal codes.uniq, codes, url
    end
  end

  test "every concept has a non-blank code and display and no asserted status" do
    EXPECTED.each_key do |url|
      ihs.resource(url)["concept"].each do |concept|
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
      ihs.resource(url)["concept"].each do |concept|
        assert_nil concept["concept"], "#{url} #{concept['code']}"
      end
    end
  end

  # --- fresh copies ------------------------------------------------------

  test "resources returns fresh copies on each call" do
    first = ihs.resources
    first[0]["url"] = "mutated"
    first[0]["concept"] << { "code" => "Z", "display" => "Injected" }
    first[1]["concept"].first["display"] = "Mutated display"
    first.clear

    again = ihs.resources
    assert_equal [ ELIGIBILITY_URL, BENEFICIARY_URL ], again.map { |r| r["url"] }
    assert_equal ELIGIBILITY_CONCEPTS, concept_pairs(again[0])
    assert_equal BENEFICIARY_CONCEPTS, concept_pairs(again[1])
  end

  test "resource returns a fresh copy on each call" do
    first = ihs.resource(ELIGIBILITY_URL)
    first["concept"].first["display"] = "Mutated display"
    first["concept"] << { "code" => "Z", "display" => "Injected" }
    first["version"] = "9.9.9"

    again = ihs.resource(ELIGIBILITY_URL)
    assert_equal "1.0.0", again["version"]
    assert_equal ELIGIBILITY_CONCEPTS, concept_pairs(again)
    assert_equal ELIGIBILITY_CONCEPTS, concept_pairs(ihs.resources.first)
  end

  test "resource returns nil for any other url" do
    assert_nil ihs.resource(nil)
    assert_nil ihs.resource("")
    assert_nil ihs.resource("   ")
    assert_nil ihs.resource("https://lakeraven.com/fhir/CodeSystem/unknown")
    assert_nil ihs.resource(ELIGIBILITY_URL.upcase)
    assert_nil ihs.resource("#{ELIGIBILITY_URL}|1.0.0")
  end

  # --- CodeSystem round trip ---------------------------------------------

  test "code_systems builds complete CodeSystems whose concept status is unknown" do
    systems = ihs.code_systems
    assert_equal [ ELIGIBILITY_URL, BENEFICIARY_URL ], systems.map(&:url)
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
    assert_same registry, ihs.register(registry)

    eligibility = registry.resolve(ELIGIBILITY_URL)
    assert_equal ELIGIBILITY_URL, eligibility.url
    assert_equal "CHS & Direct", eligibility.concept("C").display

    beneficiary = registry.resolve(BENEFICIARY_URL, "1.0.0")
    assert_equal BENEFICIARY_URL, beneficiary.url
    assert_equal "1.0.0", beneficiary.version
    assert_equal "Indian or Alaskan Native", beneficiary.concept("01").display
  end

  test "activeOnly expansion fails closed because concept status is unknown" do
    registry = ihs.register(Corvid::Terminology::Registry.new)
    expander = Corvid::Terminology::Expander.new(registry: registry)
    [ ELIGIBILITY_URL, BENEFICIARY_URL ].each do |url|
      error = assert_raises(Corvid::Terminology::ExpansionError, url) do
        expander.expand(whole_system_value_set(url), active_only: true)
      end
      assert_equal :concept_status_unknown, error.reason, url
    end

    result = expander.expand(whole_system_value_set(ELIGIBILITY_URL))
    assert_equal 4, result.fetch("expansion").fetch("total")
  end

  test "register does not touch the default configuration registry" do
    Corvid.reset_configuration!
    ihs.register(Corvid::Terminology::Registry.new)
    assert_default_registry_lacks_ihs
  end

  test "loading the engine leaves the default registry without the IHS systems" do
    Corvid.reset_configuration!
    assert_default_registry_lacks_ihs
  end

  # --- lookup: found -----------------------------------------------------

  test "lookup of every known code is found with its display" do
    EXPECTED.each do |url, expected|
      expected[:concepts].each do |code, display|
        result = ihs.lookup(url, code)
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

  # --- lookup: could not determine ---------------------------------------

  test "lookup of an unknown eligibility code could not determine" do
    [ "X", "Z", " C", "C ", "c", "CHS", "P1" ].each do |code|
      assert_not_found ihs.lookup(ELIGIBILITY_URL, code), :unknown_code, code
    end
  end

  test "lookup of an unknown beneficiary code could not determine" do
    [ "99", "25", "26", "1", "001", " 01", "01 ", "00", "34" ].each do |code|
      assert_not_found ihs.lookup(BENEFICIARY_URL, code), :unknown_code, code
    end
  end

  test "codes are matched exactly across systems" do
    assert_not_found ihs.lookup(ELIGIBILITY_URL, "01"), :unknown_code, "01"
    assert_not_found ihs.lookup(BENEFICIARY_URL, "C"), :unknown_code, "C"
  end

  test "lookup of a non-String code is never coerced" do
    [ 1, 1.0, :C, :"01", [ "C" ], { "code" => "C" } ].each do |code|
      result = ihs.lookup(ELIGIBILITY_URL, code)
      assert_not_found result, :unknown_code, code.inspect
      result = ihs.lookup(BENEFICIARY_URL, code)
      assert_not_found result, :unknown_code, code.inspect
    end
  end

  test "lookup of a missing code could not determine" do
    [ nil, "", " ", "\t\n" ].each do |code|
      assert_not_found ihs.lookup(ELIGIBILITY_URL, code), :missing_code, code.inspect
      assert_not_found ihs.lookup(BENEFICIARY_URL, code), :missing_code, code.inspect
    end
  end

  test "lookup in an unknown, nil or blank system could not determine" do
    systems = [
      nil, "", "  ",
      "https://lakeraven.com/fhir/CodeSystem/unknown",
      ELIGIBILITY_URL.upcase,
      "#{ELIGIBILITY_URL}|1.0.0",
      "http://snomed.info/sct"
    ]
    systems.each do |system|
      assert_not_found ihs.lookup(system, "C"), :unknown_system, system.inspect
      assert_not_found ihs.lookup(system, "01"), :unknown_system, system.inspect
    end
  end

  test "lookup never returns determined_no" do
    cases = [
      [ ELIGIBILITY_URL, "C" ], [ ELIGIBILITY_URL, "I" ], [ ELIGIBILITY_URL, "X" ],
      [ ELIGIBILITY_URL, nil ], [ nil, "C" ], [ BENEFICIARY_URL, "25" ], [ BENEFICIARY_URL, 1 ]
    ]
    cases.each do |system, code|
      refute_equal :determined_no, ihs.lookup(system, code).determination
    end
  end

  test "Ineligible is a found code, not a determination" do
    result = ihs.lookup(ELIGIBILITY_URL, "I")
    assert result.found?
    assert_equal "Ineligible", result.display
    assert_equal :found, result.determination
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

  def assert_default_registry_lacks_ihs
    registry = Corvid.configuration.terminology_registry
    [ ELIGIBILITY_URL, BENEFICIARY_URL ].each do |url|
      error = assert_raises(Corvid::Terminology::ExpansionError) { registry.resolve(url) }
      assert_equal :unknown_code_system, error.reason
    end
  end
end
