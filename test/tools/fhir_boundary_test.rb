# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "date"
require_relative "../../tools/fhir_boundary"

# The stock-FHIR boundary: the generic adapter path may reach only the certified-API surface
# (FHIR R4 resources, standard operations, the adapter's own HTTP plumbing). Anything
# vendor-specific must be declared in the exception registry with a justification and a sunset
# date, and the check fails closed on anything it cannot read, parse or determine.
class FhirBoundaryTest < Minitest::Test
  REPO_ROOT = File.expand_path("../..", __dir__)
  ADAPTER = "lib/corvid/adapters/fhir_adapter.rb"
  REGISTRY = "config/fhir_boundary_exceptions.yml"
  TODAY = Date.new(2026, 12, 12)
  EMPTY_REGISTRY = "exceptions: []\n"
  VENDOR_FLOWSHEET = <<~'BODY'
    def vendor_flowsheet(id)
      http_get("#{@base_url}/api/vendor/flowsheets/#{id}")
    end
  BODY

  def setup
    @root = Dir.mktmpdir("fhir_boundary")
    FhirBoundary::GENERIC_PATH.each do |rel|
      target = File.join(@root, rel)
      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(File.join(REPO_ROOT, rel), target)
    end
    write_registry(EMPTY_REGISTRY)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  # --- helpers -------------------------------------------------------------------------------

  def write_registry(text)
    path = File.join(@root, REGISTRY)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def append(rel, text)
    File.write(File.join(@root, rel), text, mode: "a")
  end

  # Re-opens the adapter class at the end of the copied file and adds the given method(s).
  def inject(body)
    indented = body.lines.map { |line| line.strip.empty? ? line : "      #{line}" }.join
    append(ADAPTER, "\nmodule Corvid\n  module Adapters\n    class FhirAdapter\n#{indented}" \
                    "    end\n  end\nend\n")
  end

  def line_of(rel, needle)
    index = File.readlines(File.join(@root, rel)).rindex { |line| line.include?(needle) }
    refute_nil index, "#{needle.inspect} not found in #{rel}"
    index + 1
  end

  def check(files: FhirBoundary::GENERIC_PATH, registry: REGISTRY)
    FhirBoundary.check(root: @root, files: files, registry: registry, today: TODAY)
  end

  def kinds_at(result, method)
    result.findings.select { |f| f.location == "#{ADAPTER}##{method}" }.map(&:kind)
  end

  def assert_clean(result)
    assert result.ok?, result.message
    assert_empty result.findings
    assert_empty result.errors
  end

  # One finding kind at one synthetic method, and nothing else anywhere.
  def assert_only_finding(result, method, kind)
    refute result.ok?, "expected a #{kind} finding at ##{method}"
    assert_empty result.errors
    assert_equal [ kind ], kinds_at(result, method).uniq
    assert_equal [ "#{ADAPTER}##{method}" ], result.findings.map(&:location).uniq
    assert_includes result.message, REGISTRY
  end

  def assert_registry_error(result)
    refute result.ok?, "expected the registry problem to fail the check"
    refute_empty result.errors
    result.errors.each { |error| assert_kind_of String, error }
    result.errors.each { |error| assert_includes result.message, error }
    assert_includes result.message, REGISTRY
  end

  def entry(kind, sunset: "2027-06-30", method: "vendor_flowsheet",
            justification: "Synthetic vendor flowsheet read with no stock FHIR equivalent yet", extra: nil)
    lines = [ "  - location: \"#{ADAPTER}##{method}\"", "    kind: #{kind}" ]
    lines << "    justification: \"#{justification}\"" unless justification.nil?
    lines << "    sunset: #{sunset}" unless sunset.nil?
    lines << "    #{extra}" unless extra.nil?
    "#{lines.join("\n")}\n"
  end

  # Registry exempting both findings of the vendor flowsheet call; overrides apply to the
  # second (endpoint) entry only, so each test breaks exactly one thing.
  def flowsheet_registry(**endpoint_overrides)
    "exceptions:\n#{entry('request_sink')}#{entry('endpoint', **endpoint_overrides)}"
  end

  # --- contract constants --------------------------------------------------------------------

  def test_generic_path_and_registry_path_constants
    expected = [ "lib/corvid/adapters/base.rb", "lib/corvid/adapters/fhir_adapter.rb",
                "lib/corvid/fhir_reference.rb" ]
    assert_equal expected, FhirBoundary::GENERIC_PATH
    assert_predicate FhirBoundary::GENERIC_PATH, :frozen?
    assert_equal "config/fhir_boundary_exceptions.yml", FhirBoundary::REGISTRY_PATH
  end

  def test_resource_types_and_standard_operations_constants
    %w[Patient Coverage ServiceRequest Medication Claim].each do |type|
      assert_includes FhirBoundary::R4_RESOURCE_TYPES, type
    end
    refute_includes FhirBoundary::R4_RESOURCE_TYPES, "VendorFlowsheet"
    assert_predicate FhirBoundary::R4_RESOURCE_TYPES, :frozen?
    assert_equal %w[export everything validate meta expand lookup validate-code translate match].sort,
                 FhirBoundary::STANDARD_OPERATIONS.sort
    assert_predicate FhirBoundary::STANDARD_OPERATIONS, :frozen?
  end

  # --- clean trees ---------------------------------------------------------------------------

  def test_real_tree_is_clean
    result = FhirBoundary.check(root: REPO_ROOT, files: FhirBoundary::GENERIC_PATH,
                                registry: FhirBoundary::REGISTRY_PATH, today: Date.today)
    assert result.ok?, result.message
    assert_empty result.findings
    assert_empty result.errors
  end

  def test_checked_in_registry_file_exists
    assert File.file?(File.join(REPO_ROOT, "config/fhir_boundary_exceptions.yml")),
           "config/fhir_boundary_exceptions.yml must be checked in"
  end

  def test_copied_tree_with_empty_registry_is_clean
    assert_clean check
  end

  # --- findings ------------------------------------------------------------------------------

  def test_vendor_endpoint_is_request_sink_and_endpoint_with_pointer_to_registry
    inject(VENDOR_FLOWSHEET)
    result = check
    refute result.ok?, "a vendor-proprietary call in the generic path must fail"
    assert_empty result.errors
    kinds = kinds_at(result, "vendor_flowsheet")
    assert_includes kinds, :request_sink
    assert_includes kinds, :endpoint
    assert_includes result.message, "config/fhir_boundary_exceptions.yml"
    assert_includes result.message, "#{ADAPTER}:#{line_of(ADAPTER, 'api/vendor/flowsheets')}"
    assert_includes result.message, "request_sink"
    assert_includes result.message, "endpoint"
  end

  def test_finding_exposes_file_line_method_kind_detail_location
    inject(VENDOR_FLOWSHEET)
    finding = check.findings.find { |f| f.kind == :endpoint }
    refute_nil finding, "expected an :endpoint finding"
    assert_equal ADAPTER, finding.file
    assert_equal line_of(ADAPTER, "api/vendor/flowsheets"), finding.line
    assert_equal "vendor_flowsheet", finding.method
    assert_equal "#{ADAPTER}#vendor_flowsheet", finding.location
    assert_kind_of String, finding.detail
    refute_empty finding.detail
  end

  def test_net_http_outside_plumbing_is_transport
    inject(<<~BODY)
      def vendor_fetch
        Net::HTTP.get(URI("https://vendor.example.test/x"))
      end
    BODY
    result = check
    assert_only_finding result, "vendor_fetch", :transport
    assert_includes result.message, "#{ADAPTER}:#{line_of(ADAPTER, 'vendor.example.test')}"
  end

  def test_net_http_response_class_is_not_a_finding
    inject(<<~BODY)
      def created_or_ok?(response)
        response.is_a?(Net::HTTPSuccess) || response.is_a?(Net::HTTPCreated)
      end
    BODY
    assert_clean check
  end

  def test_backtick_command_is_transport
    inject(<<~BODY)
      def vendor_shell(id)
        `vendor-cli flowsheet \#{id}`
      end
    BODY
    assert_only_finding check, "vendor_shell", :transport
  end

  def test_non_r4_resource_type_literal_is_resource_type
    inject(<<~BODY)
      def vendor_read(id)
        fhir_read("VendorFlowsheet", id)
      end
    BODY
    result = check
    assert_only_finding result, "vendor_read", :resource_type
    assert_includes result.message, "#{ADAPTER}:#{line_of(ADAPTER, 'VendorFlowsheet')}"
  end

  def test_r4_resource_type_literal_is_clean
    inject(<<~BODY)
      def stock_read(id)
        fhir_read("Patient", id)
      end
    BODY
    assert_clean check
  end

  def test_undeterminable_resource_type_fails_closed
    inject(<<~BODY)
      def dyn(kind, id)
        fhir_read(kind, id)
      end
    BODY
    assert_only_finding check, "dyn", :resource_type
  end

  def test_non_standard_operation_is_operation
    inject(<<~'BODY')
      def vendor_match(id)
        fhir_read("Patient", "#{id}/$vendor-match")
      end
    BODY
    result = check
    assert_only_finding result, "vendor_match", :operation
    assert_includes result.message, "#{ADAPTER}:#{line_of(ADAPTER, '$vendor-match')}"
  end

  def test_standard_operation_is_clean
    inject(<<~'BODY')
      def everything(id)
        fhir_read("Patient", "#{id}/$everything")
      end
    BODY
    assert_clean check
  end

  def test_unlisted_require_is_require_at_top
    append(ADAPTER, "\nrequire \"faraday\"\n")
    result = check
    refute result.ok?, "an unlisted require must fail"
    assert_empty result.errors
    assert_equal [ :require ], result.findings.map(&:kind).uniq
    finding = result.findings.first
    assert_equal "(top)", finding.method
    assert_equal "#{ADAPTER}#(top)", finding.location
    assert_equal line_of(ADAPTER, 'require "faraday"'), finding.line
    assert_includes result.message, REGISTRY
  end

  def test_send_is_dynamic_dispatch
    inject(<<~BODY)
      def vendor_dispatch
        send(:http_get, "x")
      end
    BODY
    result = check
    refute result.ok?, "dynamic dispatch must fail"
    assert_includes kinds_at(result, "vendor_dispatch"), :dynamic_dispatch
    assert_equal [ "#{ADAPTER}#vendor_dispatch" ], result.findings.map(&:location).uniq
  end

  def test_violation_in_another_generic_file_is_reported_under_that_file
    append("lib/corvid/fhir_reference.rb", "\nrequire \"httparty\"\n")
    result = check
    refute result.ok?, "every file of the generic path is checked"
    assert_equal [ "lib/corvid/fhir_reference.rb#(top)" ], result.findings.map(&:location).uniq
    assert_equal [ :require ], result.findings.map(&:kind).uniq
  end

  # --- fail closed on source files -----------------------------------------------------------

  def test_syntax_error_in_generic_file_is_an_error_naming_the_file
    File.write(File.join(@root, "lib/corvid/fhir_reference.rb"), "module Corvid\n  def broken(\n")
    result = check
    refute result.ok?, "an unparseable file must fail, not be skipped"
    assert(result.errors.any? { |error| error.include?("lib/corvid/fhir_reference.rb") }, result.message)
    assert_includes result.message, "lib/corvid/fhir_reference.rb"
  end

  def test_missing_generic_file_is_an_error_naming_the_file
    FileUtils.rm(File.join(@root, "lib/corvid/adapters/base.rb"))
    result = check
    refute result.ok?, "a missing file must fail, not be skipped"
    assert(result.errors.any? { |error| error.include?("lib/corvid/adapters/base.rb") }, result.message)
  end

  def test_listed_file_that_never_existed_is_an_error
    result = check(files: FhirBoundary::GENERIC_PATH + [ "lib/corvid/adapters/absent.rb" ])
    refute result.ok?, "a listed file that does not exist must fail"
    assert(result.errors.any? { |error| error.include?("lib/corvid/adapters/absent.rb") }, result.message)
  end

  def test_file_errors_are_not_exemptible
    File.write(File.join(@root, ADAPTER), "class Broken\n  def vendor_flowsheet(\n")
    write_registry(flowsheet_registry)
    result = check
    refute result.ok?, "a registry entry must not excuse an unparseable file"
    assert(result.errors.any? { |error| error.include?(ADAPTER) }, result.message)
  end

  # --- registry ------------------------------------------------------------------------------

  def test_registry_entries_exempt_matching_findings
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry)
    assert_clean check
  end

  def test_registry_accepts_sunset_given_as_string
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(sunset: '"2027-06-30"'))
    assert_clean check
  end

  def test_registry_entry_exempts_only_its_own_kind
    inject(VENDOR_FLOWSHEET)
    write_registry("exceptions:\n#{entry('request_sink')}")
    result = check
    refute result.ok?, "the undeclared :endpoint finding must still fail"
    assert_empty result.errors
    assert_equal [ :endpoint ], result.findings.map(&:kind).uniq
  end

  def test_registry_entry_exempts_only_its_own_location
    inject(VENDOR_FLOWSHEET)
    inject(<<~'BODY')
      def vendor_notes(id)
        http_get("#{@base_url}/api/vendor/notes/#{id}")
      end
    BODY
    write_registry(flowsheet_registry)
    result = check
    refute result.ok?, "an undeclared exception elsewhere must still fail"
    assert_empty result.errors
    assert_equal [ "#{ADAPTER}#vendor_notes" ], result.findings.map(&:location).uniq
  end

  def test_sunset_equal_to_today_is_expired
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(sunset: "2026-12-12"))
    result = check
    assert_registry_error result
    assert_includes result.message, "expired"
  end

  def test_sunset_in_the_past_is_expired
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(sunset: "2026-01-31"))
    result = check
    assert_registry_error result
    assert_includes result.message, "expired"
  end

  def test_missing_sunset_is_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(sunset: nil))
    assert_registry_error check
  end

  def test_blank_sunset_is_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(sunset: '""'))
    assert_registry_error check
  end

  def test_unparseable_sunset_is_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(sunset: "next year"))
    assert_registry_error check
  end

  def test_blank_justification_is_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(justification: "   "))
    assert_registry_error check
  end

  def test_missing_justification_is_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(justification: nil))
    assert_registry_error check
  end

  def test_unknown_key_is_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(extra: "owner: synthetic-team"))
    assert_registry_error check
  end

  def test_unknown_kind_is_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry("exceptions:\n#{entry('request_sink')}#{entry('endpoint')}#{entry('vendor_magic')}")
    assert_registry_error check
  end

  def test_stale_entry_on_clean_tree_is_an_error
    write_registry(flowsheet_registry)
    result = check
    assert_registry_error result
    assert_empty result.findings
  end

  def test_entry_that_is_not_a_hash_is_an_error
    write_registry("exceptions:\n  - just a string\n")
    assert_registry_error check
  end

  def test_missing_registry_file_is_an_error
    FileUtils.rm(File.join(@root, REGISTRY))
    assert_registry_error check
  end

  def test_exceptions_nil_is_an_error
    write_registry("exceptions:\n")
    assert_registry_error check
  end

  def test_exceptions_not_an_array_is_an_error
    write_registry("exceptions:\n  location: nowhere\n")
    assert_registry_error check
  end

  def test_top_level_not_a_hash_is_an_error
    write_registry("- exceptions\n")
    assert_registry_error check
  end

  def test_invalid_yaml_is_an_error
    write_registry("exceptions: [\n  - location: \"unterminated\n")
    assert_registry_error check
  end
end
