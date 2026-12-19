# frozen_string_literal: true

require "test_helper"

class Corvid::Terminology::IhsSiteCodeSystemsTest < ActiveSupport::TestCase
  SERVICE_UNIT_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-service-unit"
  COMMUNITY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-community"
  HEALTH_RECORD_CATEGORY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-health-record-category"
  SITE_URLS = [ SERVICE_UNIT_URL, COMMUNITY_URL, HEALTH_RECORD_CATEGORY_URL ].freeze

  IHS_ELIGIBILITY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-service-eligibility"
  IHS_BENEFICIARY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-beneficiary-classification"
  AUTHORIZATION_STATUS_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-chs-approval-status"
  MEDICAL_PRIORITY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-prc-medical-priority"
  OTHER_SLICE_URLS = [ IHS_ELIGIBILITY_URL, IHS_BENEFICIARY_URL, AUTHORIZATION_STATUS_URL, MEDICAL_PRIORITY_URL ].freeze

  STATUS_PROPERTY_CODES = %w[status inactive].freeze
  UNICODE_BLANKS = [ "\u00A0", "\u3000", "\u2028", "\u200B", "\uFEFF", " \u00A0 ", "\u200B \u3000\t" ].freeze
  INVISIBLE_ONLY = [
    "\u3164", "\u115F", "\u1160", "\uFFA0", "\u034F", "\uFE0F", "\u180B", "\u17B4",
    "\u2800", "\uFFFC", "\u0301", "\u0000", "\u001B", "\u007F", "\u3164 \u200B"
  ].freeze
  INVISIBLE_LOOKUP_CODES = [ "\u3164", "\u2800", "\u0000", "\u034F", "\uFFFC", "\u0301", "\u3164 \u200B" ].freeze
  NOT_VISIBLE = [ "\u{E000}", "\uF8FF", "\u{10FFFD}", "\u0378", "\uFFFF", "\uFFFE", "\u{E000}\uFFFF" ].freeze
  FIXTURES = File.expand_path("../../fixtures/terminology/ihs_site_code_systems", __dir__)

  EXPECTED = {
    SERVICE_UNIT_URL => { name: "IHSServiceUnit", title: "IHS Service Unit Codes" },
    COMMUNITY_URL => { name: "IHSCommunity", title: "IHS Community Codes" },
    HEALTH_RECORD_CATEGORY_URL => { name: "IHSHealthRecordCategory", title: "IHS Health Record Category Codes" }
  }.freeze

  COMPLETE_FIXTURES = {
    SERVICE_UNIT_URL => [ "service-unit-complete.json",
                          [ [ "EX01", "Example Service Unit One" ], [ "EX02", "Example Service Unit Two" ] ] ],
    COMMUNITY_URL => [ "community-complete.json",
                       [ [ "EX01", "Example Community One" ], [ "EX02", "Example Community Two" ] ] ],
    HEALTH_RECORD_CATEGORY_URL => [ "health-record-category-complete.json",
                                    [ [ "EX01", "Example Record Category One" ], [ "EX02", "Example Record Category Two" ] ] ]
  }.freeze
  FRAGMENT_FIXTURE = "service-unit-fragment.json"

  INVALID_SYSTEMS = [
    nil, "", "  ",
    "https://lakeraven.com/fhir/CodeSystem/unknown",
    SERVICE_UNIT_URL.upcase, COMMUNITY_URL.upcase, HEALTH_RECORD_CATEGORY_URL.upcase,
    "#{SERVICE_UNIT_URL}|1.0.0", "#{COMMUNITY_URL}|1.0.0", "#{HEALTH_RECORD_CATEGORY_URL}|1.0.0",
    " #{SERVICE_UNIT_URL}", "#{COMMUNITY_URL} ",
    *OTHER_SLICE_URLS,
    "http://snomed.info/sct",
    :ihs_service_unit
  ].freeze

  def site
    Corvid::Terminology::IhsSiteCodeSystems
  end

  teardown do
    Corvid.reset_configuration!
  end

  # --- constants and shipped resources -----------------------------------

  test "url constants are the published canonical urls" do
    assert_equal SERVICE_UNIT_URL, site::SERVICE_UNIT_URL
    assert_equal COMMUNITY_URL, site::COMMUNITY_URL
    assert_equal HEALTH_RECORD_CATEGORY_URL, site::HEALTH_RECORD_CATEGORY_URL
  end

  test "resources returns service unit, community and health record category, in that order" do
    resources = site.resources
    assert_equal SITE_URLS, resources.map { |r| r["url"] }
    resources.each { |r| assert_kind_of Hash, r }
  end

  test "each shipped resource carries the required CodeSystem metadata" do
    EXPECTED.each do |url, expected|
      resource = site.resource(url)
      refute_nil resource, url
      assert_equal "CodeSystem", resource["resourceType"]
      assert_equal url, resource["url"]
      assert_equal "1.0.0", resource["version"]
      assert_equal expected[:name], resource["name"]
      assert_equal expected[:title], resource["title"]
      assert_equal "active", resource["status"]
      assert_equal false, resource["experimental"]
      assert_equal true, resource["caseSensitive"]
      assert_kind_of String, resource["publisher"]
      refute_empty resource["publisher"].strip
      assert_kind_of String, resource["description"]
      refute_empty resource["description"].strip
      assert_includes resource["description"], "site", url
    end
  end

  test "each shipped resource is definition-only: content not-present, no concept, no count" do
    SITE_URLS.each do |url|
      resource = site.resource(url)
      assert_equal "not-present", resource["content"], url
      refute resource.key?("concept"), "#{url} must not ship concepts"
      refute resource.key?("count"), "#{url} must not ship a count"
    end
  end

  test "no shipped resource declares a status or inactive property" do
    SITE_URLS.each do |url|
      declared = Array(site.resource(url)["property"]).select { |p| STATUS_PROPERTY_CODES.include?(p["code"]) }
      assert_empty declared, url
    end
  end

  # --- fresh copies ------------------------------------------------------

  test "resources returns fresh copies on each call" do
    first = site.resources
    first[0]["url"] = "mutated"
    first[1]["concept"] = [ { "code" => "EX99", "display" => "Injected" } ]
    first[2]["content"] = "complete"
    first[2]["count"] = 1
    first.clear

    again = site.resources
    assert_equal SITE_URLS, again.map { |r| r["url"] }
    again.each do |resource|
      assert_equal "not-present", resource["content"]
      refute resource.key?("concept")
      refute resource.key?("count")
    end
  end

  test "resource returns a fresh copy on each call" do
    first = site.resource(COMMUNITY_URL)
    first["version"] = "9.9.9"
    first["content"] = "complete"
    first["concept"] = [ { "code" => "EX99", "display" => "Injected" } ]
    first["description"] = "mutated"

    again = site.resource(COMMUNITY_URL)
    assert_equal "1.0.0", again["version"]
    assert_equal "not-present", again["content"]
    refute again.key?("concept")
    assert_includes again["description"], "site"
    refute site.resources[1].key?("concept")
  end

  test "resource returns nil for any other url" do
    INVALID_SYSTEMS.each do |url|
      assert_nil site.resource(url), url.inspect
    end
  end

  test "slice 1 and slice 2 modules do not publish the site urls" do
    site.resources.map { |r| r["url"] }.each do |url|
      assert_nil Corvid::Terminology::IhsCodeSystems.resource(url), url
      assert_nil Corvid::Terminology::PrcCodeSystems.resource(url), url
    end
  end

  # --- CodeSystem objects ------------------------------------------------

  test "code_systems builds incomplete CodeSystems with no concepts" do
    systems = site.code_systems
    assert_equal SITE_URLS, systems.map(&:url)
    systems.each do |system|
      assert_kind_of Corvid::Terminology::CodeSystem, system
      assert_equal "1.0.0", system.version
      assert_equal "not-present", system.content
      refute system.complete?, system.url
      assert_empty system.all_concepts, system.url
      assert_nil system.concept("EX01"), system.url
    end
  end

  # --- registry ----------------------------------------------------------

  test "register adds all three systems to the given registry and returns it" do
    registry = Corvid::Terminology::Registry.new
    assert_same registry, site.register(registry)

    SITE_URLS.each do |url|
      resolved = registry.resolve(url, "1.0.0")
      assert_equal url, resolved.url
      refute resolved.complete?, url
      assert_empty resolved.all_concepts, url
    end
  end

  test "register is atomic when any one of the three is already registered" do
    SITE_URLS.each_with_index do |url, index|
      registry = Corvid::Terminology::Registry.new
      registry.register(site.code_systems[index])

      error = assert_raises(ArgumentError, url) { site.register(registry) }
      assert_includes error.message, url
      (SITE_URLS - [ url ]).each { |other| assert_unknown_system(registry, other) }
    end
  end

  test "register twice raises and leaves the registry as it was" do
    registry = site.register(Corvid::Terminology::Registry.new)
    assert_raises(ArgumentError) { site.register(registry) }
    SITE_URLS.each { |url| assert_equal url, registry.resolve(url).url }
  end

  test "site, IHS and PRC code systems register side by side in one registry" do
    registry = Corvid::Terminology::Registry.new
    Corvid::Terminology::IhsCodeSystems.register(registry)
    Corvid::Terminology::PrcCodeSystems.register(registry)
    assert_same registry, site.register(registry)

    assert_equal "CHS & Direct", registry.resolve(IHS_ELIGIBILITY_URL).concept("C").display
    assert_equal "Indian or Alaskan Native", registry.resolve(IHS_BENEFICIARY_URL).concept("01").display
    assert_equal "DENIED", registry.resolve(AUTHORIZATION_STATUS_URL).concept("D").display
    assert_equal "ELECTIVE (Priority 3): Justifiable", registry.resolve(MEDICAL_PRIORITY_URL).concept("3").display
    SITE_URLS.each { |url| assert_equal url, registry.resolve(url).url }
  end

  test "register does not touch the default configuration registry" do
    Corvid.reset_configuration!
    site.register(Corvid::Terminology::Registry.new)
    assert_default_registry_lacks_site_systems
  end

  test "loading the engine leaves the default registry without the site systems" do
    Corvid.reset_configuration!
    registry = Corvid.configuration.terminology_registry
    site.code_systems.each { |system| assert_unknown_system(registry, system.url) }
  end

  test "expanding a whole shipped system fails closed because it has no concepts" do
    registry = site.register(Corvid::Terminology::Registry.new)
    expander = Corvid::Terminology::Expander.new(registry: registry)
    SITE_URLS.each do |url|
      error = assert_raises(Corvid::Terminology::ExpansionError, url) do
        expander.expand(whole_system_value_set(url))
      end
      assert_equal :incomplete_code_system, error.reason, url
    end
  end

  # --- lookup against the shipped definitions ----------------------------

  test "lookup in an unknown, nil, blank, versioned or other-slice system is unknown_system" do
    INVALID_SYSTEMS.each do |system|
      [ "EX01", nil, "", 1 ].each do |code|
        assert_not_found site.lookup(system, code), :unknown_system, "#{system.inspect} #{code.inspect}"
      end
    end
  end

  test "lookup of a missing code in a shipped system is missing_code" do
    SITE_URLS.each do |url|
      [ nil, "", " ", "\t\n" ].each do |code|
        assert_not_found site.lookup(url, code), :missing_code, "#{url} #{code.inspect}"
      end
    end
  end

  test "lookup of any other code in a shipped system is concepts_not_present" do
    codes = [ "EX01", "EX02", "X", " EX01", "ex01", 1, 1.0, :EX01, [ "EX01" ], { "code" => "EX01" } ]
    SITE_URLS.each do |url|
      codes.each do |code|
        result = site.lookup(url, code)
        assert_not_found result, :concepts_not_present, "#{url} #{code.inspect}"
        assert_equal url, result.system
      end
    end
  end

  test "shipped lookup never returns determined_no" do
    cases = SITE_URLS.product([ "EX01", nil, "", 1 ]) + [ [ nil, "EX01" ], [ IHS_ELIGIBILITY_URL, "C" ] ]
    cases.each do |system, code|
      refute_equal :determined_no, site.lookup(system, code).determination, "#{system.inspect} #{code.inspect}"
    end
  end

  # --- site_table: acceptance --------------------------------------------

  test "site_table accepts a synthetic complete table for each url" do
    COMPLETE_FIXTURES.each do |url, (filename, _concepts)|
      table = site.site_table(fixture(filename))
      assert_kind_of Corvid::Terminology::IhsSiteCodeSystems::SiteTable, table
      assert_equal url, table.url
      assert_equal "example-site-2026.1", table.version
      assert_equal "complete", table.content
      assert table.complete?, url
    end
  end

  test "site_table accepts a synthetic fragment table, which is not complete" do
    table = site.site_table(fixture(FRAGMENT_FIXTURE))
    assert_equal SERVICE_UNIT_URL, table.url
    assert_equal "example-site-2026.1-fragment", table.version
    assert_equal "fragment", table.content
    refute table.complete?
  end

  test "site_table accepts a deeply frozen resource" do
    table = site.site_table(deep_freeze(fixture("community-complete.json")))
    assert table.lookup("EX01").found?
  end

  test "site table code_system has the table url, version and concepts" do
    COMPLETE_FIXTURES.each do |url, (filename, concepts)|
      system = site.site_table(fixture(filename)).code_system
      assert_kind_of Corvid::Terminology::CodeSystem, system
      assert_equal url, system.url
      assert_equal "example-site-2026.1", system.version
      assert system.complete?, url
      assert_equal concepts, system.all_concepts.map { |c| [ c.code, c.display ] }
    end
  end

  test "site table code_system registers and expands" do
    table = site.site_table(fixture("health-record-category-complete.json"))
    registry = Corvid::Terminology::Registry.new
    registry.register(table.code_system)

    resolved = registry.resolve(HEALTH_RECORD_CATEGORY_URL, "example-site-2026.1")
    assert_equal "Example Record Category One", resolved.concept("EX01").display
    expansion = Corvid::Terminology::Expander.new(registry: registry)
                                             .expand(whole_system_value_set(HEALTH_RECORD_CATEGORY_URL))
                                             .fetch("expansion")
    assert_equal 2, expansion.fetch("total")
  end

  test "fixtures use synthetic codes and displays only" do
    (COMPLETE_FIXTURES.values.map(&:first) + [ FRAGMENT_FIXTURE ]).each do |filename|
      table = site.site_table(fixture(filename))
      assert_equal fixture(filename).fetch("concept").size, table.code_system.all_concepts.size, filename
      fixture(filename).fetch("concept").each do |concept|
        assert_match(/\AEX\d+\z/, concept["code"], filename)
        assert concept["display"].start_with?("Example "), "#{filename} #{concept['display']}"
      end
    end
  end

  # --- site_table: rejection ---------------------------------------------

  test "site_table rejects anything that is not a Hash" do
    [ nil, "", "{}", [], [ fixture("service-unit-complete.json") ], 1, :code_system ].each do |value|
      assert_raises(ArgumentError, value.inspect) { site.site_table(value) }
    end
  end

  test "site_table rejects a Hash with symbol keys" do
    symbolized = fixture("service-unit-complete.json").transform_keys(&:to_sym)
    assert_raises(ArgumentError) { site.site_table(symbolized) }
  end

  test "site_table rejects a wrong or missing resourceType" do
    [ nil, "", "ValueSet", "codesystem", "CODESYSTEM", " CodeSystem", :CodeSystem ].each do |type|
      assert_rejected(type.inspect) { |r| r["resourceType"] = type }
    end
    assert_rejected("no resourceType") { |r| r.delete("resourceType") }
  end

  test "site_table rejects any url other than the three site urls" do
    INVALID_SYSTEMS.each do |url|
      assert_rejected(url.inspect) { |r| r["url"] = url }
    end
    assert_rejected("no url") { |r| r.delete("url") }
  end

  test "site_table rejects a missing, blank or non-String version" do
    [ nil, "", "   ", 1, 1.0, :v1, [ "1" ] ].each do |version|
      assert_rejected(version.inspect) { |r| r["version"] = version }
    end
    assert_rejected("no version") { |r| r.delete("version") }
  end

  test "site_table rejects content other than complete or fragment" do
    [ nil, "", "not-present", "example", "supplement", "Complete", "complete ", :complete ].each do |content|
      assert_rejected(content.inspect) { |r| r["content"] = content }
    end
    assert_rejected("no content") { |r| r.delete("content") }
  end

  test "site_table rejects the shipped definition-only resource" do
    SITE_URLS.each do |url|
      assert_raises(ArgumentError, url) { site.site_table(site.resource(url)) }
    end
  end

  test "site_table rejects a missing, empty or non-Array concept list" do
    [ nil, [], {}, "EX01", { "code" => "EX01", "display" => "Example Service Unit One" } ].each do |concepts|
      assert_rejected(concepts.inspect) { |r| r["concept"] = concepts }
    end
    assert_rejected("no concept") { |r| r.delete("concept") }
  end

  test "site_table rejects a concept entry that is not a Hash" do
    [ nil, "EX01", [ "EX01", "Example Service Unit One" ], 1 ].each do |entry|
      assert_rejected(entry.inspect) { |r| r["concept"] << entry }
    end
  end

  test "site_table rejects a missing, blank or non-String code" do
    [ nil, "", "  ", "\t", 1, :EX03, [ "EX03" ] ].each do |code|
      assert_rejected(code.inspect) { |r| r["concept"][0]["code"] = code }
    end
    assert_rejected("no code") { |r| r["concept"][0].delete("code") }
  end

  test "site_table rejects a missing, blank or non-String display" do
    [ nil, "", "  ", "\n", 1, :Example, [ "Example" ] ].each do |display|
      assert_rejected(display.inspect) { |r| r["concept"][1]["display"] = display }
    end
    assert_rejected("no display") { |r| r["concept"][1].delete("display") }
  end

  test "site_table rejects duplicate codes" do
    assert_rejected("duplicate") do |r|
      r["concept"] << { "code" => "EX01", "display" => "Example Service Unit Again" }
    end
  end

  test "site_table rejects nested concepts" do
    assert_rejected("nested") do |r|
      r["concept"][0]["concept"] = [ { "code" => "EX03", "display" => "Example Nested Service Unit" } ]
    end
    assert_rejected("empty nested") { |r| r["concept"][0]["concept"] = [] }
  end

  test "a rejected site table leaves its argument unchanged" do
    resource = fixture("service-unit-complete.json")
    resource["concept"] << { "code" => "EX01", "display" => "Example Service Unit Again" }
    before = Marshal.load(Marshal.dump(resource))
    assert_raises(ArgumentError) { site.site_table(resource) }
    assert_equal before, resource
  end

  # --- site_table: copy on load ------------------------------------------

  test "site_table never mutates its argument" do
    resource = fixture("service-unit-complete.json")
    before = Marshal.load(Marshal.dump(resource))
    table = site.site_table(resource)
    table.lookup("EX01")
    table.code_system
    assert_equal before, resource
  end

  test "later mutation of the argument never changes the table" do
    resource = fixture("service-unit-complete.json")
    table = site.site_table(resource)

    resource["url"] = COMMUNITY_URL
    resource["version"] = "mutated"
    resource["content"] = "fragment"
    resource["concept"][0]["display"] = "Mutated display"
    resource["concept"][0]["code"] = "EX09"
    resource["concept"] << { "code" => "EX03", "display" => "Example Injected" }

    assert_equal SERVICE_UNIT_URL, table.url
    assert_equal "example-site-2026.1", table.version
    assert table.complete?
    assert_equal "Example Service Unit One", table.lookup("EX01").display
    assert_site_not_found table.lookup("EX03"), SERVICE_UNIT_URL, :unknown_code, "EX03"
    assert_site_not_found table.lookup("EX09"), SERVICE_UNIT_URL, :unknown_code, "EX09"
    assert_equal %w[EX01 EX02], table.code_system.all_concepts.map(&:code)
    assert_equal "Example Service Unit One", table.code_system.concept("EX01").display
  end

  # --- SiteTable#lookup --------------------------------------------------

  test "site table lookup of every code in the table is found with its display" do
    COMPLETE_FIXTURES.each do |url, (filename, concepts)|
      table = site.site_table(fixture(filename))
      concepts.each do |code, display|
        result = table.lookup(code)
        assert result.found?, "#{url} #{code}"
        assert_equal url, result.system
        assert_equal code, result.code
        assert_equal display, result.display
        assert_nil result.reason
        assert_equal :found, result.determination
      end
    end
  end

  test "site table lookup of a missing code is missing_code" do
    table = site.site_table(fixture("community-complete.json"))
    [ nil, "", " ", "\t\n" ].each do |code|
      assert_site_not_found table.lookup(code), COMMUNITY_URL, :missing_code, code.inspect
    end
  end

  test "site table lookup of any other code is unknown_code and never coerced" do
    table = site.site_table(fixture("service-unit-complete.json"))
    codes = [
      "EX03", "EX1", " EX01", "EX01 ", "ex01", "Ex01", "Example Service Unit One",
      :EX01, 1, 1.0, [ "EX01" ], { "code" => "EX01" }
    ]
    codes.each do |code|
      assert_site_not_found table.lookup(code), SERVICE_UNIT_URL, :unknown_code, code.inspect
    end
  end

  test "site tables for different urls keep their own displays" do
    community = site.site_table(fixture("community-complete.json"))
    service_unit = site.site_table(fixture("service-unit-complete.json"))
    assert_equal "Example Community One", community.lookup("EX01").display
    assert_equal "Example Service Unit One", service_unit.lookup("EX01").display
  end

  test "a fragment table finds its codes and cannot determine the rest" do
    table = site.site_table(fixture(FRAGMENT_FIXTURE))
    found = table.lookup("EX01")
    assert found.found?
    assert_equal "Example Service Unit One", found.display
    assert_equal :found, found.determination

    [ "EX02", "EX99" ].each do |code|
      assert_site_not_found table.lookup(code), SERVICE_UNIT_URL, :unknown_code, code
    end
    assert_site_not_found table.lookup(nil), SERVICE_UNIT_URL, :missing_code, "nil"
  end

  test "site table lookup never returns determined_no" do
    tables = [ site.site_table(fixture("service-unit-complete.json")), site.site_table(fixture(FRAGMENT_FIXTURE)) ]
    tables.each do |table|
      [ "EX01", "EX02", "EX99", nil, "", 1, :EX01 ].each do |code|
        refute_equal :determined_no, table.lookup(code).determination, "#{table.content} #{code.inspect}"
      end
    end
  end

  # --- site_table: flat, active tables only ------------------------------

  test "site_table rejects a concept that carries any property" do
    properties = [
      [],
      [ { "code" => "status", "valueCode" => "retired" } ],
      [ { "code" => "inactive", "valueBoolean" => true } ],
      [ { "code" => "inactive", "valueBoolean" => false } ],
      [ { "code" => "parent", "valueCode" => "EX02" } ],
      [ { "code" => "child", "valueCode" => "EX02" } ],
      nil
    ]
    properties.each do |property|
      assert_rejected(property.inspect) { |r| r["concept"][0]["property"] = property }
    end
  end

  test "site_table rejects a status other than exactly active" do
    [ nil, "", "retired", "draft", "unknown", "Active", "active ", :active ].each do |status|
      assert_rejected(status.inspect) { |r| r["status"] = status }
    end
    assert_rejected("no status") { |r| r.delete("status") }
  end

  # --- site_table: Unicode and encoding ----------------------------------

  test "site_table rejects a code, display or version made only of Unicode blanks" do
    UNICODE_BLANKS.each do |blank|
      assert_rejected("code #{blank.inspect}") { |r| r["concept"][0]["code"] = blank }
      assert_rejected("display #{blank.inspect}") { |r| r["concept"][1]["display"] = blank }
      assert_rejected("version #{blank.inspect}") { |r| r["version"] = blank }
    end
  end

  test "site_table rejects a code with leading or trailing whitespace" do
    [ " EX03", "EX03 ", "\tEX03", "EX03\n", "EX03\u00A0", "\u3000EX03", "EX03\u2028" ].each do |code|
      assert_rejected(code.inspect) { |r| r["concept"][0]["code"] = code }
    end
  end

  test "site_table rejects look-alike codes that differ only by surrounding whitespace" do
    assert_rejected("EX01 with trailing NBSP") do |r|
      r["concept"] << { "code" => "EX01\u00A0", "display" => "Example Service Unit Look-alike" }
    end
  end

  test "site_table raises ArgumentError for an invalid or non-UTF-8 code, display or version" do
    bad_strings.each do |label, bad|
      { "code" => ->(r) { r["concept"][0]["code"] = bad.dup },
        "display" => ->(r) { r["concept"][1]["display"] = bad.dup },
        "version" => ->(r) { r["version"] = bad.dup } }.each do |field, mutate|
        resource = fixture("service-unit-complete.json")
        mutate.call(resource)
        error = assert_raises(ArgumentError, "#{field} #{label}") { site.site_table(resource) }
        assert_kind_of ArgumentError, error, "#{field} #{label}"
      end
    end
  end

  # --- site_table: count -------------------------------------------------

  test "site_table accepts a count equal to the number of concepts" do
    resource = fixture("service-unit-complete.json")
    resource["count"] = 2
    assert site.site_table(resource).lookup("EX01").found?
  end

  test "site_table rejects a count that is not an Integer equal to the number of concepts" do
    [ 99, 1, 0, -2, "2", 2.0, nil, [ 2 ] ].each do |count|
      assert_rejected(count.inspect) { |r| r["count"] = count }
    end
  end

  # --- site_table: JSON value types only ---------------------------------

  test "site_table accepts JSON value types anywhere in the resource" do
    resource = fixture("service-unit-complete.json")
    resource["extension"] = [
      { "url" => "https://example.org/ext", "valueDecimal" => 1.5, "valueInteger" => 3,
        "valueBoolean" => false, "valueString" => "Example", "valueNull" => nil,
        "nested" => [ { "deeper" => [ true ] } ] }
    ]
    assert site.site_table(resource).lookup("EX01").found?
  end

  test "site_table rejects a non-JSON value anywhere and does not freeze it" do
    example_struct = Struct.new(:code)
    values = {
      "Struct" => example_struct.new("EX01"),
      "Set" => Set.new([ "EX01" ]),
      "Object" => Object.new,
      "Time" => Time.at(0),
      "Symbol" => :EX01
    }
    values.each do |label, value|
      [ ->(r) { r["extension"] = [ { "url" => "https://example.org/ext", "value" => value } ] },
        ->(r) { r["extension"] = value },
        ->(r) { r["concept"][0]["designation"] = [ value ] } ].each_with_index do |mutate, index|
        resource = fixture("service-unit-complete.json")
        mutate.call(resource)
        assert_raises(ArgumentError, "#{label} at #{index}") { site.site_table(resource) }
        refute value.frozen?, "#{label} at #{index} was frozen" unless value.is_a?(Symbol)
      end
    end
  end

  test "site_table rejects a non-String key anywhere" do
    [ :url, 1, nil ].each do |key|
      assert_rejected("extension key #{key.inspect}") { |r| r["extension"] = [ { key => "https://example.org/ext" } ] }
      assert_rejected("concept key #{key.inspect}") { |r| r["concept"][0][key] = "Example" }
    end
  end

  test "site_table rejects a self-referential resource with ArgumentError" do
    resource = fixture("service-unit-complete.json")
    loop_hash = { "url" => "https://example.org/ext" }
    loop_hash["self"] = loop_hash
    resource["extension"] = [ loop_hash ]
    assert_raises(ArgumentError) { site.site_table(resource) }

    resource = fixture("service-unit-complete.json")
    loop_array = []
    loop_array << loop_array
    resource["extension"] = loop_array
    assert_raises(ArgumentError) { site.site_table(resource) }
  end

  test "site_table rejects nesting deeper than 100 levels with ArgumentError" do
    [ 150, 10_000 ].each do |depth|
      resource = fixture("service-unit-complete.json")
      resource["extension"] = nested_value(depth)
      assert_raises(ArgumentError, depth.to_s) { site.site_table(resource) }
    end
  end

  # --- SiteTable construction --------------------------------------------

  test "SiteTable.new is not callable from outside" do
    assert_raises(NoMethodError) do
      Corvid::Terminology::IhsSiteCodeSystems::SiteTable.new(fixture("service-unit-complete.json"))
    end
    assert site.site_table(fixture("service-unit-complete.json")).lookup("EX01").found?
  end

  test "every public SiteTable class method validates its resource" do
    table_class = Corvid::Terminology::IhsSiteCodeSystems::SiteTable
    builders = table_class.singleton_methods(false).select { |name| table_class.respond_to?(name) }
    invalid = {
      "other url" => ->(r) { r["url"] = "https://example.org/fhir/CodeSystem/other" },
      "content not-present" => ->(r) { r["content"] = "not-present" },
      "concept property" => ->(r) { r["concept"][0]["property"] = [ { "code" => "status", "valueCode" => "retired" } ] },
      "status retired" => ->(r) { r["status"] = "retired" },
      "NBSP display" => ->(r) { r["concept"][1]["display"] = "\u00A0" }
    }

    assert site.site_table(fixture("service-unit-complete.json")).lookup("EX01").found?
    builders.each do |name|
      invalid.each do |label, mutate|
        resource = fixture("service-unit-complete.json")
        mutate.call(resource)
        built = nil
        assert_raises(ArgumentError, "SiteTable.#{name} with #{label}") { built = table_class.public_send(name, resource) }
        assert_nil built, "SiteTable.#{name} with #{label} returned a table"
      end

      table = table_class.public_send(name, fixture("service-unit-complete.json"))
      assert_kind_of table_class, table, "SiteTable.#{name} with a valid resource"
      assert table.lookup("EX01").found?, "SiteTable.#{name} lookup EX01"
    end
  end

  # --- lookup of invalid or Unicode-blank codes --------------------------

  test "site table lookup of an invalid or non-UTF-8 code is unknown_code and never raises" do
    table = site.site_table(fixture("service-unit-complete.json"))
    bad_strings.each do |label, code|
      assert_site_not_found table.lookup(code), SERVICE_UNIT_URL, :unknown_code, label
    end
  end

  test "shipped lookup of an invalid or non-UTF-8 code is concepts_not_present and never raises" do
    SITE_URLS.each do |url|
      bad_strings.each do |label, code|
        assert_not_found site.lookup(url, code), :concepts_not_present, "#{url} #{label}"
      end
    end
  end

  test "lookup of a code made only of Unicode blanks is missing_code" do
    table = site.site_table(fixture("service-unit-complete.json"))
    UNICODE_BLANKS.each do |code|
      assert_site_not_found table.lookup(code), SERVICE_UNIT_URL, :missing_code, code.inspect
      SITE_URLS.each do |url|
        assert_not_found site.lookup(url, code), :missing_code, "#{url} #{code.inspect}"
      end
    end
  end

  # --- site_table: visible text only -------------------------------------

  test "site_table refuses a code, display or version with no visible character, with exactly ArgumentError" do
    INVISIBLE_ONLY.each do |invisible|
      assert_refused("code #{invisible.inspect}") { |r| r["concept"][0]["code"] = invisible }
      assert_refused("display #{invisible.inspect}") { |r| r["concept"][1]["display"] = invisible }
      assert_refused("version #{invisible.inspect}") { |r| r["version"] = invisible }
    end
  end

  test "site_table refuses a control character inside a display or version" do
    [ "Example\u0000Service Unit", "Example Service Unit\u001B", "\u001BExample Service Unit" ].each do |display|
      assert_refused("display #{display.inspect}") { |r| r["concept"][1]["display"] = display }
    end
    [ "example\u0000site", "example-site\u001B", "example\u007Fsite" ].each do |version|
      assert_refused("version #{version.inspect}") { |r| r["version"] = version }
    end
  end

  test "site_table refuses a code with any invisible or control character" do
    [
      "EX\u200B01", "EX01\u3164", "EX01\u034F", "EX01\uFE0F", "EX01\u0000", "\u3164EX03",
      "EX\t01", "EX\u001B01", "EX01\u007F", "EX\u2800\u0031", "EX01\uFFFC", "EX\u00A001"
    ].each do |code|
      assert_refused(code.inspect) { |r| r["concept"][0]["code"] = code }
    end
  end

  test "site_table refuses an invisible look-alike of an existing code" do
    [ "EX01\u3164", "EX01\u034F", "EX01\uFE0F", "EX\u200B01", "EX01\u0000" ].each do |code|
      assert_refused("look-alike #{code.inspect}") do |r|
        r["concept"] << { "code" => code, "display" => "Example Service Unit Look-alike" }
      end
    end
  end

  test "site_table refuses a code or display that is not in Unicode NFC" do
    assert_refused("NFD code") { |r| r["concept"][0]["code"] = "EXe\u0301" }
    assert_refused("NFD display") { |r| r["concept"][1]["display"] = "Example Service Unit Caf" + "e\u0301" }
  end

  test "site_table accepts an NFC code and display" do
    resource = fixture("service-unit-complete.json")
    resource["concept"][0]["code"] = "EX\u00E9"
    resource["concept"][1]["display"] = "Example Service Unit Caf\u00E9"
    table = site.site_table(resource)
    assert_equal "Example Service Unit One", table.lookup("EX\u00E9").display
    assert_equal "Example Service Unit Caf\u00E9", table.lookup("EX02").display
  end

  # --- site_table: modifiers, caseSensitive, supplements -----------------

  test "site_table refuses modifierExtension anywhere, even empty" do
    modifier = [ { "url" => "https://example.org/fhir/StructureDefinition/modifier", "valueBoolean" => true } ]
    [ modifier, [] ].each do |value|
      assert_refused("top level #{value.inspect}") { |r| r["modifierExtension"] = deep_dup(value) }
      assert_refused("concept #{value.inspect}") { |r| r["concept"][0]["modifierExtension"] = deep_dup(value) }
      assert_refused("inside extension #{value.inspect}") do |r|
        r["extension"] = [ { "url" => "https://example.org/ext", "modifierExtension" => deep_dup(value) } ]
      end
      assert_refused("deep inside extension #{value.inspect}") do |r|
        r["extension"] = [ { "url" => "https://example.org/ext",
                             "extension" => [ { "url" => "inner", "modifierExtension" => deep_dup(value) } ] } ]
      end
    end
  end

  test "site_table refuses caseSensitive other than exactly true" do
    [ false, "true", nil, 1, "false" ].each do |value|
      assert_refused("caseSensitive #{value.inspect}") { |r| r["caseSensitive"] = value }
    end
  end

  test "site_table accepts caseSensitive true or absent" do
    resource = fixture("service-unit-complete.json")
    resource.delete("caseSensitive")
    assert site.site_table(resource).lookup("EX01").found?
    assert site.site_table(fixture("service-unit-complete.json")).lookup("EX01").found?
  end

  test "site_table refuses any supplements key" do
    [ "https://example.org/fhir/CodeSystem/other", SERVICE_UNIT_URL, "", nil ].each do |value|
      assert_refused("supplements #{value.inspect}") { |r| r["supplements"] = value }
    end
  end

  # --- site_table: fragment count ----------------------------------------

  test "site_table accepts a fragment count that is an Integer at least the number of concepts" do
    [ 50, 1 ].each do |count|
      resource = fixture(FRAGMENT_FIXTURE)
      resource["count"] = count
      table = site.site_table(resource)
      refute table.complete?, count.to_s
      assert table.lookup("EX01").found?, count.to_s
    end
  end

  test "site_table refuses a fragment count below the number of concepts or not an Integer" do
    [ 0, -1, "50", 50.0, nil, [ 50 ] ].each do |count|
      assert_refused("fragment count #{count.inspect}", FRAGMENT_FIXTURE) { |r| r["count"] = count }
    end
    assert_refused("fragment count below 2 concepts", FRAGMENT_FIXTURE) do |r|
      r["concept"] << { "code" => "EX02", "display" => "Example Service Unit Two" }
      r["count"] = 1
    end
  end

  # --- site_table: shared containers and odd objects ---------------------

  test "site_table accepts one container reused in two places without a cycle" do
    resource = fixture("service-unit-complete.json")
    shared_extension = { "url" => "https://example.org/ext", "valueString" => "Example" }
    resource["concept"][0]["extension"] = [ shared_extension ]
    resource["concept"][1]["extension"] = [ shared_extension ]
    assert site.site_table(resource).lookup("EX01").found?, "shared extension Hash"

    resource = fixture("service-unit-complete.json")
    shared_array = []
    resource["identifier"] = shared_array
    resource["useContext"] = shared_array
    assert site.site_table(resource).lookup("EX01").found?, "shared empty Array"

    resource = fixture("service-unit-complete.json")
    shared_list = [ { "url" => "https://example.org/ext", "valueBoolean" => true } ]
    resource["extension"] = shared_list
    resource["concept"][0]["extension"] = shared_list
    assert site.site_table(resource).lookup("EX02").found?, "shared extension Array"
  end

  test "site_table still refuses a cycle through a shared container" do
    resource = fixture("service-unit-complete.json")
    outer = { "url" => "https://example.org/ext" }
    inner = { "url" => "https://example.org/inner", "back" => [ outer ] }
    outer["extension"] = [ inner ]
    resource["extension"] = [ outer ]
    assert_raises(ArgumentError) { site.site_table(resource) }
  end

  test "site_table refuses a String subclass anywhere with ArgumentError" do
    subclass = Class.new(String)
    cases = {
      "code" => ->(r) { r["concept"][0]["code"] = subclass.new("EX03") },
      "display" => ->(r) { r["concept"][1]["display"] = subclass.new("Example Service Unit Two") },
      "version" => ->(r) { r["version"] = subclass.new("example-site-2026.1") },
      "url" => ->(r) { r["url"] = subclass.new(SERVICE_UNIT_URL) },
      "extension value" => ->(r) { r["extension"] = [ { "url" => "https://example.org/ext", "valueString" => subclass.new("Example") } ] },
      "top-level key" => ->(r) { r[subclass.new("copyright")] = "Example Site" },
      "concept key" => ->(r) { r["concept"][0][subclass.new("definition")] = "Example" }
    }
    cases.each do |label, mutate|
      assert_refused("String subclass #{label}") { |r| mutate.call(r) }
    end
  end

  test "site_table refuses a BasicObject anywhere with ArgumentError" do
    error = assert_raises(ArgumentError, "whole resource") { site.site_table(BasicObject.new) }
    assert_equal ArgumentError, error.class, "whole resource"

    cases = {
      "extension value" => ->(r) { r["extension"] = [ { "url" => "https://example.org/ext", "value" => BasicObject.new } ] },
      "extension" => ->(r) { r["extension"] = BasicObject.new },
      "concept entry" => ->(r) { r["concept"] << BasicObject.new },
      "code" => ->(r) { r["concept"][0]["code"] = BasicObject.new }
    }
    cases.each do |label, mutate|
      assert_refused("BasicObject #{label}") { |r| mutate.call(r) }
    end
  end

  # --- lookup of codes with no visible character -------------------------

  test "lookup of a code with no visible character is missing_code" do
    table = site.site_table(fixture("service-unit-complete.json"))
    INVISIBLE_LOOKUP_CODES.each do |code|
      assert_site_not_found table.lookup(code), SERVICE_UNIT_URL, :missing_code, code.inspect
      SITE_URLS.each do |url|
        assert_not_found site.lookup(url, code), :missing_code, "#{url} #{code.inspect}"
      end
    end
  end

  # --- site_table: identity hashes and container subclasses --------------

  test "site_table refuses a compare_by_identity Hash anywhere with exactly ArgumentError" do
    modifier = [ { "url" => "https://example.org/fhir/StructureDefinition/modifier", "valueBoolean" => true } ]
    cases = {
      "top level" => -> { identity_hash(fixture("service-unit-complete.json")) },
      "top level with modifierExtension" => lambda {
        identity_hash(fixture("service-unit-complete.json")).tap { |r| r["modifierExtension".dup] = deep_dup(modifier) }
      },
      "concept" => lambda {
        fixture("service-unit-complete.json").tap { |r| r["concept"][0] = identity_hash(r["concept"][0]) }
      },
      "concept with modifierExtension" => lambda {
        fixture("service-unit-complete.json").tap do |r|
          r["concept"][0] = identity_hash(r["concept"][0]).tap { |c| c["modifierExtension".dup] = deep_dup(modifier) }
        end
      },
      "extension" => lambda {
        fixture("service-unit-complete.json").tap do |r|
          r["extension"] = [ identity_hash({ "url" => "https://example.org/ext", "valueString" => "Example" }) ]
        end
      },
      "extension with modifierExtension" => lambda {
        fixture("service-unit-complete.json").tap do |r|
          r["extension"] = [ identity_hash({ "url" => "https://example.org/ext" })
                               .tap { |e| e["modifierExtension".dup] = deep_dup(modifier) } ]
        end
      }
    }
    cases.each do |label, build|
      error = assert_raises(ArgumentError, label) { site.site_table(build.call) }
      assert_equal ArgumentError, error.class, label
    end
  end

  test "site_table refuses a Hash or Array subclass anywhere, even one whose key? lies" do
    hash_class = Class.new(Hash) { def key?(_key) = false }
    array_class = Class.new(Array)
    modifier = [ { "url" => "https://example.org/fhir/StructureDefinition/modifier", "valueBoolean" => true } ]
    lying = ->(source) { hash_class.new.merge!(source).tap { |h| h["modifierExtension"] = deep_dup(modifier) } }

    cases = {
      "Hash subclass as the whole resource" => -> { lying.call(fixture("service-unit-complete.json")) },
      "plain Hash subclass as the whole resource" => -> { hash_class.new.merge!(fixture("service-unit-complete.json")) },
      "Hash subclass as a concept" => lambda {
        fixture("service-unit-complete.json").tap { |r| r["concept"][0] = lying.call(r["concept"][0]) }
      },
      "Hash subclass as an extension" => lambda {
        fixture("service-unit-complete.json").tap { |r| r["extension"] = [ lying.call({ "url" => "https://example.org/ext" }) ] }
      },
      "Array subclass as the whole resource" => -> { array_class.new([ fixture("service-unit-complete.json") ]) },
      "Array subclass as the concept list" => lambda {
        fixture("service-unit-complete.json").tap { |r| r["concept"] = array_class.new(r["concept"]) }
      },
      "Array subclass as the extension list" => lambda {
        fixture("service-unit-complete.json").tap do |r|
          r["extension"] = array_class.new([ { "url" => "https://example.org/ext", "valueBoolean" => true } ])
        end
      }
    }
    cases.each do |label, build|
      error = assert_raises(ArgumentError, label) { site.site_table(build.call) }
      assert_equal ArgumentError, error.class, label
    end
  end

  test "site_table accepts a Hash with a default value or default proc when its keys are fine" do
    with_default = ->(source) { Hash.new("active").merge!(source) }
    with_proc = ->(source) { Hash.new { |_hash, key| "Example #{key}" }.merge!(source) }

    [ with_default, with_proc ].each_with_index do |wrap, index|
      top = wrap.call(fixture("service-unit-complete.json"))
      assert site.site_table(top).lookup("EX01").found?, "top level #{index}"

      resource = fixture("service-unit-complete.json")
      resource["concept"][0] = wrap.call(resource["concept"][0])
      assert_equal "Example Service Unit One", site.site_table(resource).lookup("EX01").display, "concept #{index}"
    end
  end

  # --- site_table: visible is an allowlist -------------------------------

  test "site_table refuses a display or version made only of private-use, unassigned or noncharacter code points" do
    NOT_VISIBLE.each do |text|
      assert_refused("display #{text.inspect}") { |r| r["concept"][1]["display"] = text }
      assert_refused("version #{text.inspect}") { |r| r["version"] = text }
    end
  end

  test "site_table refuses a code containing a private-use, unassigned or noncharacter code point" do
    [ "EX01\uFFFF", "EX01\u{E000}", "\uFFFF", "EX01\uFFFE", "EX01\uF8FF", "EX01\u{10FFFD}", "EX01\u0378" ].each do |code|
      assert_refused(code.inspect) { |r| r["concept"][0]["code"] = code }
    end
  end

  test "lookup of a code made only of private-use, unassigned or noncharacter code points is missing_code" do
    table = site.site_table(fixture("service-unit-complete.json"))
    NOT_VISIBLE.each do |code|
      assert_site_not_found table.lookup(code), SERVICE_UNIT_URL, :missing_code, code.inspect
      SITE_URLS.each do |url|
        assert_not_found site.lookup(url, code), :missing_code, "#{url} #{code.inspect}"
      end
    end
  end

  test "site_table accepts ordinary text in displays and codes" do
    displays = [
      "Example Cl\u00EDnica", "Example \u8A3A\u7642\u6240", "Example \u2600\uFE0F Unit",
      "Example \u2014 Unit (Two)", "Example \u00DCnit"
    ]
    displays.each do |display|
      resource = fixture("service-unit-complete.json")
      resource["concept"][1]["display"] = display
      assert_equal display, site.site_table(resource).lookup("EX02").display, display.inspect
    end

    [ "EX-01", "EX.01", "EX_01", "\u00C9X01" ].each do |code|
      resource = fixture("service-unit-complete.json")
      resource["concept"][0]["code"] = code
      assert_equal "Example Service Unit One", site.site_table(resource).lookup(code).display, code.inspect
    end
  end

  test "site_table refuses a code with an internal single space" do
    assert_refused("EX 01") { |r| r["concept"][0]["code"] = "EX 01" }
  end

  # --- lookup of a BasicObject -------------------------------------------

  test "lookup of a BasicObject code or system is not found and never raises" do
    table = site.site_table(fixture("service-unit-complete.json"))
    assert_site_not_found table.lookup(BasicObject.new), SERVICE_UNIT_URL, :unknown_code, "table BasicObject code"
    SITE_URLS.each do |url|
      assert_not_found site.lookup(url, BasicObject.new), :concepts_not_present, "#{url} BasicObject code"
    end
    assert_not_found site.lookup(BasicObject.new, "EX01"), :unknown_system, "BasicObject system"
  end

  # --- refusal messages --------------------------------------------------

  test "a refused display names the real reason" do
    reasons = {
      /NFC/ => "Example Service Unit Caf" + "e\u0301",
      /control/ => "Example\u0000Service Unit",
      /visible/ => "\u200B"
    }
    reasons.each do |pattern, display|
      resource = fixture("service-unit-complete.json")
      resource["concept"][1]["display"] = display
      error = assert_raises(ArgumentError, display.inspect) { site.site_table(resource) }
      assert_match pattern, error.message, display.inspect
    end
  end

  # --- isolation ---------------------------------------------------------

  test "loading a site table does not change the shipped definitions" do
    site.site_table(fixture("service-unit-complete.json"))

    refute site.resource(SERVICE_UNIT_URL).key?("concept")
    assert_equal "not-present", site.resource(SERVICE_UNIT_URL)["content"]
    assert_not_found site.lookup(SERVICE_UNIT_URL, "EX01"), :concepts_not_present, "shipped EX01"
    assert_empty site.code_systems.first.all_concepts
  end

  test "slice 1 and slice 2 lookups are unaffected and do not know the site urls" do
    site.site_table(fixture("service-unit-complete.json"))

    assert_equal "CHS & Direct", Corvid::Terminology::IhsCodeSystems.lookup(IHS_ELIGIBILITY_URL, "C").display
    assert_equal "APPROVED", Corvid::Terminology::PrcCodeSystems.lookup(AUTHORIZATION_STATUS_URL, "A").display
    SITE_URLS.each do |url|
      assert_not_found Corvid::Terminology::IhsCodeSystems.lookup(url, "EX01"), :unknown_system, url
      assert_not_found Corvid::Terminology::PrcCodeSystems.lookup(url, "EX01"), :unknown_system, url
    end
  end

  private

  def fixture(filename)
    JSON.parse(File.read(File.join(FIXTURES, filename)))
  end

  def assert_rejected(label)
    resource = fixture("service-unit-complete.json")
    yield resource
    assert_raises(ArgumentError, label) { site.site_table(resource) }
  end

  def assert_refused(label, filename = "service-unit-complete.json")
    resource = fixture(filename)
    yield resource
    error = assert_raises(ArgumentError, label) { site.site_table(resource) }
    assert_equal ArgumentError, error.class, label
  end

  def deep_dup(value)
    Marshal.load(Marshal.dump(value))
  end

  def identity_hash(source)
    source.each_with_object({}.compare_by_identity) { |(key, value), hash| hash[key.dup] = value }
  end

  def bad_strings
    {
      "invalid UTF-8" => "EX\xFF".dup.force_encoding("UTF-8"),
      "UTF-16LE" => "EX03".encode("UTF-16LE"),
      "ISO-8859-1" => "\xC9".dup.force_encoding("ISO-8859-1"),
      "invalid UTF-8 blank" => " \xFF ".dup.force_encoding("UTF-8")
    }
  end

  def nested_value(depth)
    value = "Example"
    depth.times { |level| value = level.even? ? [ value ] : { "nested" => value } }
    value
  end

  def whole_system_value_set(url)
    { "resourceType" => "ValueSet", "compose" => { "include" => [ { "system" => url } ] } }
  end

  def deep_freeze(value)
    case value
    when Hash then value.each_value { |nested| deep_freeze(nested) }
    when Array then value.each { |nested| deep_freeze(nested) }
    end
    value.freeze
  end

  def assert_not_found(result, reason, label)
    assert_kind_of Corvid::Terminology::IhsCodeSystems::LookupResult, result
    refute result.found?, "expected not found for #{label}"
    assert_nil result.display, "display must be nil for #{label}"
    assert_equal reason, result.reason, "reason for #{label}"
    assert_equal :could_not_determine, result.determination, "determination for #{label}"
  end

  def assert_site_not_found(result, url, reason, label)
    refute result.found?, "expected not found for #{label}"
    assert_equal url, result.system, "system for #{label}"
    assert_nil result.display, "display must be nil for #{label}"
    assert_equal reason, result.reason, "reason for #{label}"
    assert_equal :could_not_determine, result.determination, "determination for #{label}"
  end

  def assert_unknown_system(registry, url)
    error = assert_raises(Corvid::Terminology::ExpansionError, url) { registry.resolve(url) }
    assert_equal :unknown_code_system, error.reason, url
  end

  def assert_default_registry_lacks_site_systems
    registry = Corvid.configuration.terminology_registry
    SITE_URLS.each { |url| assert_unknown_system(registry, url) }
  end
end
