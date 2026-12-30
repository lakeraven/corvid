# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "date"
require "yaml"
require "open3"
require "rbconfig"
require "digest"
require_relative "../../tools/fhir_boundary"

# The stock-FHIR boundary: the generic adapter path may reach only the certified-API surface
# (FHIR R4 resources, standard operations, the adapter's own HTTP plumbing). Anything
# vendor-specific must be declared in the exception registry with a justification and a sunset
# date, and the check fails closed on anything it cannot read, parse or determine.
class FhirBoundaryTest < Minitest::Test
  REPO_ROOT = File.expand_path("../..", __dir__)
  ADAPTER = "lib/corvid/adapters/fhir_adapter.rb"
  REGISTRY = "config/fhir_boundary_exceptions.yml"
  PLUMBING_FILE = "config/fhir_boundary_plumbing.yml"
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
    copy_plumbing_file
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

  # The recorded plumbing fingerprints travel with the copied tree, so an edit to pinned plumbing
  # in a test is measured against what is checked in. Until the file is checked in nothing is
  # copied and the round-3 tests fail.
  def copy_plumbing_file
    source = File.join(REPO_ROOT, PLUMBING_FILE)
    FileUtils.cp(source, File.join(@root, PLUMBING_FILE)) if File.file?(source)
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

  def check(files: FhirBoundary::GENERIC_PATH, registry: REGISTRY, today: TODAY)
    FhirBoundary.check(root: @root, files: files, registry: registry, today: today, **plumbing_keyword)
  end

  # `plumbing:` is new in round 3. test_check_accepts_a_plumbing_keyword pins it; until the check
  # accepts it the earlier rounds' tests keep running without it instead of all raising.
  def plumbing_keyword
    accepted = FhirBoundary.method(:check).parameters.any? { |_, name| name == :plumbing }
    accepted ? { plumbing: PLUMBING_FILE } : {}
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

  # The exact kinds at each location, and nothing else anywhere: { "method" => kinds }.
  def assert_findings(result, expected, file: ADAPTER)
    refute result.ok?, "expected findings #{expected.inspect}"
    assert_empty result.errors
    actual = result.findings.group_by(&:location).transform_values { |found| found.map(&:kind).uniq.sort }
    assert_equal expected.to_h { |method, kinds| [ "#{file}##{method}", Array(kinds).sort ] }, actual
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
                "lib/corvid/fhir_reference.rb", "lib/corvid/value_objects.rb",
                "lib/corvid/adapter_error.rb",
                "lib/corvid/adapters/ports.rb", "lib/corvid/adapters/ports/ehr.rb",
                "lib/corvid/adapters/ports/vault.rb", "lib/corvid/adapters/ports/clearinghouse.rb",
                "lib/corvid/adapters/ports/payments.rb", "lib/corvid/adapters/ports/budget.rb",
                "lib/corvid/adapters/unsupported_operation.rb" ]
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
    assert_findings result, { "vendor_flowsheet" => %i[endpoint request_sink] }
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
    # Round 4 (A.c): a static part other than `/$<standard operation>` is :endpoint as well.
    assert_findings result, { "vendor_match" => %i[endpoint operation] }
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
    assert_only_finding check, "vendor_dispatch", :dynamic_dispatch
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
    refute_empty result.errors
    assert(result.errors.any? { |error| error.include?(ADAPTER) }, result.message)
    assert_empty result.findings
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

  # --- round 2: allowlists -------------------------------------------------------------------
  # Each bypass below slipped past the round-1 denylist. Several kinds may fire for one
  # snippet; the test name carries the kind round 2 required, and ROUND_TWO_EXACT pins the
  # exact kinds at each location under the round-3 contract, so no scenario passes because an
  # unrelated rule happened to fire.

  FHIR_READ_CALL = 'http_get("#{@base_url}/#{resource_type}/#{id}")'
  BUILD_HTTP_DEF = "def build_http(uri)\n"

  # Methods injected into the re-opened Corvid::Adapters::FhirAdapter.
  INJECTED_BYPASSES = {
    "alias_keyword_to_sink" => [ :dynamic_dispatch, <<~'BODY' ],
      alias vendor_get http_get

      def vendor_flowsheet(id)
        vendor_get("#{@base_url}/api/vendor/#{id}")
      end
    BODY
    "alias_method_to_sink" => [ :dynamic_dispatch, <<~BODY ],
      alias_method :vendor_get, :http_get
    BODY
    "public_method_call" => [ :dynamic_dispatch, <<~BODY ],
      def vendor_dispatch
        public_method(:http_get).call("x")
      end
    BODY
    "instance_method_bind_call" => [ :dynamic_dispatch, <<~BODY ],
      def vendor_dispatch
        self.class.instance_method(:http_get).bind_call(self, "x")
      end
    BODY
    "symbol_to_proc_call" => [ :dynamic_dispatch, <<~BODY ],
      def vendor_dispatch
        :http_get.to_proc.call(self, "x")
      end
    BODY
    "sink_called_on_a_receiver" => [ :request_sink, <<~'BODY' ],
      def vendor_flowsheet(id)
        me = self
        me.http_get("https://vendor.example.test/api/#{id}")
      end
    BODY
    "build_http_is_a_sink" => [ :request_sink, <<~BODY ],
      def vendor_fetch
        build_http(URI("https://vendor.example.test/api")).get("/api")
      end
    BODY
    "singleton_def_named_like_plumbing" => [ :transport, <<~BODY ],
      def self.build_http(u)
        Net::HTTP.get(URI(u))
      end
    BODY
    "unlisted_constant_vendor_sdk" => [ :constant, <<~BODY ],
      def vendor_const(id)
        VendorSdk::Client.new.get("/api/vendor")
      end
    BODY
    "unlisted_constant_undefined_corvid_class" => [ :constant, <<~BODY ],
      def vendor_const(id)
        Corvid::Adapters::VendorClient.new.flowsheet(id)
      end
    BODY
    "unlisted_constant_net_http_session" => [ :constant, <<~BODY ],
      def vendor_const(id)
        Net::HTTPSession.get(URI("https://vendor.example.test/x"))
      end
    BODY
    "unlisted_constant_object_prefixed_net_http" => [ :constant, <<~BODY ],
      def vendor_const(id)
        Object::Net::HTTP.get(URI("https://vendor.example.test/x"))
      end
    BODY
    "unlisted_constant_process" => [ :constant, <<~BODY ],
      def vendor_const(id)
        Process.spawn("vendor-cli")
      end
    BODY
    "unlisted_constant_addrinfo" => [ :constant, <<~BODY ],
      def vendor_const(id)
        Addrinfo.tcp("vendor.example.test", 443)
      end
    BODY
    "dynamic_constant_path" => [ :constant, <<~BODY ],
      def vendor_const(id)
        n = Net
        n::HTTP.get(URI("https://vendor.example.test/x"))
      end
    BODY
    "receiverless_fork" => [ :transport, <<~BODY ],
      def vendor_fork
        fork { }
      end
    BODY
    "open_on_uri_result" => [ :transport, <<~BODY ],
      def vendor_open
        URI("https://vendor.example.test/x").open
      end
    BODY
    "wrapper_id_argument_with_dot_segment" => [ :endpoint, <<~'BODY' ],
      def vendor_read(id)
        fhir_read("Patient", "../api/vendor/flowsheets/#{id}")
      end
    BODY
    "wrapper_id_argument_with_vendor_suffix" => [ :endpoint, <<~'BODY' ],
      def vendor_read(id)
        fhir_read("Binary", "#{id}/_vendor/flowsheet-export")
      end
    BODY
    "base_url_written_outside_initialize" => [ :endpoint, <<~BODY ],
      def repoint
        @base_url = "https://vendor.example.test/api"
      end
    BODY
    "operation_percent_encoded_dollar" => [ :operation, <<~'BODY' ],
      def vendor_op(id)
        path = "#{id}/%24vendor-match"
        path
      end
    BODY
    "operation_dollar_alone" => [ :operation, <<~'BODY' ],
      def vendor_op(id)
        path = "#{id}/" + "$" + "vendor-match"
        path
      end
    BODY
    "operation_dollar_underscore" => [ :operation, <<~'BODY' ],
      def vendor_op(id)
        path = "#{id}/$_vendor"
        path
      end
    BODY
    "operation_dollar_in_query_string" => [ :operation, <<~'BODY' ],
      def vendor_op(id)
        path = "_id=1&x=$vendor-match"
        path
      end
    BODY
    "operation_in_symbol_literal" => [ :operation, <<~'BODY' ]
      def vendor_op(id)
        name = :"$vendor-match"
        name
      end
    BODY
  }.freeze

  # Code appended at the top level of the copied adapter file, outside FhirAdapter.
  APPENDED_BYPASSES = {
    "plumbing_named_def_in_another_class" => [ :transport, <<~'RUBY' ],
      class VendorClient
        def execute_http(path)
          Net::HTTP.get(URI("https://vendor.example.test/api/#{path}"))
        end
      end
    RUBY
    "kernel_require_with_receiver" => [ :require, %(Kernel.require "faraday"\n) ],
    "load_at_top_level" => [ :require, %(load "vendor_sdk.rb"\n) ],
    "autoload_at_top_level" => [ :require, %(autoload :VendorSdk, "vendor_sdk"\n) ],
    "wrapper_named_def_outside_fhir_adapter" => [ :resource_type, <<~RUBY ]
      module VendorW
        def clinical_search(t, id)
          fhir_read(t, id)
        end
      end
    RUBY
  }.freeze

  # Text substitutions inside the real plumbing of the copied adapter file.
  PLUMBING_EDITS = {
    "net_http_get_inside_real_build_http" => [ :transport, BUILD_HTTP_DEF,
      "#{BUILD_HTTP_DEF}        Net::HTTP.get(URI(\"https://vendor.example.test/x\"))\n" ],
    "fhir_read_url_with_dot_segment_after_resource_type" => [ :endpoint, FHIR_READ_CALL,
      'http_get("#{@base_url}/#{resource_type}/../api/vendor/#{id}")' ],
    "fhir_read_url_with_dot_segments_after_literal_type" => [ :endpoint, FHIR_READ_CALL,
      'http_get("#{@base_url}/Patient/../../vendor-api/#{id}")' ],
    "fhir_read_url_from_local_that_is_not_a_parameter" => [ :endpoint, "response = #{FHIR_READ_CALL}",
      "vendor = \"https://vendor.example.test/api/\#{id}\"\n        response = http_get(vendor)" ],
    "fhir_read_reassigns_resource_type_parameter" => [ :endpoint, "response = #{FHIR_READ_CALL}",
      "resource_type = \"api/vendor\"\n        response = #{FHIR_READ_CALL}" ]
  }.freeze

  # scenario => { "method" => every kind the round-3 contract requires there }.
  ROUND_TWO_EXACT = {
    "alias_keyword_to_sink" => { "(top)" => %i[dynamic_dispatch] },
    "alias_method_to_sink" => { "(top)" => %i[dynamic_dispatch] },
    "public_method_call" => { "vendor_dispatch" => %i[dynamic_dispatch] },
    "instance_method_bind_call" => { "vendor_dispatch" => %i[dynamic_dispatch] },
    "symbol_to_proc_call" => { "vendor_dispatch" => %i[dynamic_dispatch] },
    "sink_called_on_a_receiver" => { "vendor_flowsheet" => %i[endpoint request_sink] },
    "build_http_is_a_sink" => { "vendor_fetch" => %i[endpoint request_sink transport] },
    "singleton_def_named_like_plumbing" => { "build_http" => %i[plumbing transport] },
    "unlisted_constant_vendor_sdk" => { "vendor_const" => %i[constant transport] },
    "unlisted_constant_undefined_corvid_class" => { "vendor_const" => %i[constant] },
    "unlisted_constant_net_http_session" => { "vendor_const" => %i[constant transport] },
    "unlisted_constant_object_prefixed_net_http" => { "vendor_const" => %i[constant transport] },
    "unlisted_constant_process" => { "vendor_const" => %i[constant] },
    "unlisted_constant_addrinfo" => { "vendor_const" => %i[constant] },
    "dynamic_constant_path" => { "vendor_const" => %i[constant transport] },
    "receiverless_fork" => { "vendor_fork" => %i[transport] },
    "open_on_uri_result" => { "vendor_open" => %i[transport] },
    "wrapper_id_argument_with_dot_segment" => { "vendor_read" => %i[endpoint] },
    "wrapper_id_argument_with_vendor_suffix" => { "vendor_read" => %i[endpoint] },
    "operation_percent_encoded_dollar" => { "vendor_op" => %i[operation] },
    "operation_dollar_alone" => { "vendor_op" => %i[operation] },
    "operation_dollar_underscore" => { "vendor_op" => %i[operation] },
    "operation_dollar_in_query_string" => { "vendor_op" => %i[operation] },
    "operation_in_symbol_literal" => { "vendor_op" => %i[operation] },
    "plumbing_named_def_in_another_class" => { "(top)" => %i[constant], "execute_http" => %i[plumbing transport] },
    "kernel_require_with_receiver" => { "(top)" => %i[constant require] },
    "load_at_top_level" => { "(top)" => %i[require] },
    "autoload_at_top_level" => { "(top)" => %i[require] },
    "wrapper_named_def_outside_fhir_adapter" => { "(top)" => %i[constant],
                                                  "clinical_search" => %i[plumbing resource_type] },
    "net_http_get_inside_real_build_http" => { "build_http" => %i[plumbing transport] },
    "fhir_read_url_with_dot_segment_after_resource_type" => { "fhir_read" => %i[endpoint plumbing] },
    "fhir_read_url_with_dot_segments_after_literal_type" => { "fhir_read" => %i[endpoint plumbing] },
    "fhir_read_url_from_local_that_is_not_a_parameter" => { "fhir_read" => %i[endpoint plumbing] },
    "fhir_read_reassigns_resource_type_parameter" => { "fhir_read" => %i[endpoint plumbing] }
  }.freeze

  def substitute(rel, from, to)
    path = File.join(@root, rel)
    source = File.read(path)
    assert_equal 1, source.scan(from).length, "expected exactly one #{from.inspect} in #{rel}"
    File.write(path, source.sub(from) { to })
    assert_includes File.read(path), to, "substitution did not happen in #{rel}"
  end

  def assert_finding_kind(result, *kinds)
    refute result.ok?, "expected a #{kinds.join(' or ')} finding"
    assert_empty result.errors
    found = result.findings.map(&:kind)
    assert kinds.any? { |kind| found.include?(kind) },
           "expected #{kinds.join(' or ')} among #{found.uniq.inspect}"
  end

  def test_external_constants_allowlist
    assert_predicate FhirBoundary::EXTERNAL_CONSTANTS, :frozen?
    assert_includes FhirBoundary::EXTERNAL_CONSTANTS, "Net::HTTPSuccess"
    assert_includes FhirBoundary::EXTERNAL_CONSTANTS, "URI"
    refute_includes FhirBoundary::EXTERNAL_CONSTANTS, "Net::HTTPSession"
    refute_includes FhirBoundary::EXTERNAL_CONSTANTS, "Kernel"
  end

  # A write to @base_url is :state under round 3 and may report :endpoint as well, so this one
  # scenario has two acceptable exact sets (see test_base_url_written_outside_initialize_is_endpoint).
  def assert_round_two(name, kind, result)
    assert_finding_kind result, kind unless name == "base_url_written_outside_initialize"
    return assert_base_url_write(result, "repoint") if name == "base_url_written_outside_initialize"

    assert_findings result, ROUND_TWO_EXACT.fetch(name)
  end

  def assert_base_url_write(result, method)
    refute result.ok?, "a write to @base_url outside initialize must fail"
    assert_empty result.errors
    assert_equal [ "#{ADAPTER}##{method}" ], result.findings.map(&:location).uniq
    kinds = result.findings.map(&:kind).uniq
    assert_includes kinds, :state
    assert_empty kinds - %i[state endpoint]
  end

  INJECTED_BYPASSES.each do |name, (kind, body)|
    define_method("test_#{name}_is_#{kind}") do
      inject(body)
      assert_round_two name, kind, check
    end
  end

  APPENDED_BYPASSES.each do |name, (kind, code)|
    define_method("test_#{name}_is_#{kind}") do
      append(ADAPTER, "\n#{code}")
      assert_round_two name, kind, check
    end
  end

  PLUMBING_EDITS.each do |name, (kind, from, to)|
    define_method("test_#{name}_is_#{kind}") do
      substitute(ADAPTER, from, to)
      assert_round_two name, kind, check
    end
  end

  def test_kernel_system_with_leading_colons_is_transport_or_constant
    inject(<<~BODY)
      def vendor_shell
        ::Kernel.system("vendor-cli")
      end
    BODY
    assert_findings check, { "vendor_shell" => %i[constant transport] }
  end

  # --- round 2: robustness -------------------------------------------------------------------

  def test_empty_files_list_is_an_error
    result = check(files: [])
    refute result.ok?, "checking nothing must not pass"
    refute_empty result.errors
  end

  def test_today_given_as_string_is_an_error
    result = FhirBoundary.check(root: @root, files: FhirBoundary::GENERIC_PATH, registry: REGISTRY,
                                today: "2026-12-12")
    refute result.ok?, "a today that is not a Date must not pass"
    refute_empty result.errors
  end

  def test_invalid_byte_in_string_literal_fails_without_raising
    path = File.join(@root, ADAPTER)
    method = "      def vendor_bytes\n        \"".b + "\xff".b + "/$vendor\"\n      end\n".b
    File.binwrite(path, File.binread(path) + "\nmodule Corvid\n  module Adapters\n    class FhirAdapter\n".b +
                        method + "    end\n  end\nend\n".b)
    result = check
    refute result.ok?, "a source with an invalid byte sequence must not pass"
    assert(result.errors.any? { |error| error.include?(ADAPTER) }, result.message)
  end

  # --- round 2: registry ---------------------------------------------------------------------

  def test_unknown_top_level_key_is_an_error
    write_registry("exceptions: []\nexemptions: []\n")
    assert_registry_error check
  end

  def test_duplicate_sunset_key_in_one_entry_is_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry(flowsheet_registry(sunset: "2020-01-01", extra: "sunset: 2027-01-01"))
    assert_registry_error check
  end

  def test_two_identical_entries_are_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry("#{flowsheet_registry}#{entry('endpoint')}")
    assert_registry_error check
  end

  # --- round 3: contract constants -----------------------------------------------------------

  PINNED_PLUMBING = %w[
    fhir_read fhir_search collect_search_pages fetch_bundle_page next_search_url next_link_href
    resolve_search_url same_origin_url? path_under_base? dot_segment_path? forbidden_next_path?
    fhir_create fhir_update http_get http_post http_put execute_http build_http
    require_credential_scope! require_secure_transport! resolve_bearer_token initialize
    read_medication medication_id_from_reference medication_reference_prefix medication_id_token?
  ].freeze
  LISTED_IVARS = %w[
    @allow_insecure_http @base_url @bearer_token @ca_file @ca_path @default_headers @open_timeout
    @proxy_uri @read_timeout @token_source
  ].freeze
  ALLOWED_NAMESPACES = %w[
    Corvid Corvid::Adapters Corvid::Adapters::Base Corvid::Adapters::FhirAdapter
    Corvid::Adapters::FhirAdapter::TokenSourceError Corvid::Adapters::FhirAdapter::InsecureTransportError
    Corvid::Adapters::FhirAdapter::CredentialScopeError Corvid::FhirReference Corvid::AdapterError
    Corvid::AdapterError::Transient Corvid::AdapterError::Permanent
  ].freeze

  def test_plumbing_constant_lists_the_pinned_defs
    assert_predicate FhirBoundary::PLUMBING, :frozen?
    %w[execute_http next_search_url initialize].each { |name| assert_includes FhirBoundary::PLUMBING, name }
    assert_equal PINNED_PLUMBING.sort, FhirBoundary::PLUMBING.sort
  end

  def test_plumbing_path_constant
    assert_equal "config/fhir_boundary_plumbing.yml", FhirBoundary::PLUMBING_PATH
  end

  def test_instance_variables_constant
    assert_predicate FhirBoundary::INSTANCE_VARIABLES, :frozen?
    assert_equal LISTED_IVARS, FhirBoundary::INSTANCE_VARIABLES.map(&:to_s).sort
  end

  def test_namespaces_constant
    assert_predicate FhirBoundary::NAMESPACES, :frozen?
    assert_equal ALLOWED_NAMESPACES.sort, FhirBoundary::NAMESPACES.map(&:to_s).sort
  end

  def test_ivar_calls_constant_is_recorded_and_frozen
    assert_predicate FhirBoundary::IVAR_CALLS, :frozen?
    refute_empty FhirBoundary::IVAR_CALLS
  end

  def test_reflection_roots_stay_off_external_constants
    %w[Class Module Struct Object Kernel BasicObject ObjectSpace Binding].each do |name|
      refute_includes FhirBoundary::EXTERNAL_CONSTANTS, name
    end
  end

  def test_check_accepts_a_plumbing_keyword
    assert_includes FhirBoundary.method(:check).parameters.map(&:last), :plumbing
    assert_equal({ plumbing: PLUMBING_FILE }, plumbing_keyword)
  end

  # --- round 3: the recorded plumbing file ---------------------------------------------------

  def recorded_plumbing(root = @root)
    path = File.join(root, PLUMBING_FILE)
    assert File.file?(path), "#{PLUMBING_FILE} must be checked in (and is copied into the temp root)"
    YAML.safe_load_file(path).fetch("plumbing")
  end

  def write_plumbing(recorded)
    File.write(File.join(@root, PLUMBING_FILE), { "plumbing" => recorded }.to_yaml)
  end

  def assert_plumbing_error(result)
    refute result.ok?, "expected the plumbing file problem to fail the check"
    assert(result.errors.any? { |error| error.include?(PLUMBING_FILE) }, result.message)
    assert_includes result.message, PLUMBING_FILE
  end

  def test_checked_in_plumbing_file_exists
    assert File.file?(File.join(REPO_ROOT, PLUMBING_FILE)), "#{PLUMBING_FILE} must be checked in"
  end

  def test_checked_in_plumbing_file_records_the_current_fingerprints
    recorded = recorded_plumbing(REPO_ROOT)
    # Round 4 (B): the file records the pinned closure, not only the PLUMBING roots.
    assert_equal FhirBoundary.pinned_names(root: REPO_ROOT).sort, recorded.keys.sort
    recorded.each_value { |sha| assert_match(/\A\h{64}\z/, sha) }
    assert_equal recorded, FhirBoundary.fingerprints(root: REPO_ROOT)
  end

  def test_checked_in_plumbing_file_header_says_how_to_regenerate
    path = File.join(REPO_ROOT, PLUMBING_FILE)
    assert File.file?(path), "#{PLUMBING_FILE} must be checked in"
    header = File.readlines(path).take_while { |line| line.start_with?("#") }.join
    assert_includes header, "ruby tools/fhir_boundary.rb --fingerprints"
    assert_match(/review/i, header)
  end

  def test_fingerprints_cli_prints_the_recorded_yaml
    recorded = recorded_plumbing(REPO_ROOT)
    output, status = Open3.capture2(RbConfig.ruby, "tools/fhir_boundary.rb", "--fingerprints", chdir: REPO_ROOT)
    assert_predicate status, :success?
    assert_equal({ "plumbing" => recorded }, YAML.safe_load(output))
    assert_equal recorded, recorded_plumbing(REPO_ROOT), "--fingerprints must not write the file"
  end

  def test_fingerprints_ignore_comments_and_whitespace
    before = FhirBoundary.fingerprints(root: @root)
    substitute(ADAPTER, BUILD_HTTP_DEF, "#{BUILD_HTTP_DEF}        # synthetic note\n\n")
    substitute(ADAPTER, "http = klass.new(uri.host, uri.port)", "http   =   klass.new(uri.host,   uri.port)")
    assert_equal before, FhirBoundary.fingerprints(root: @root)
  end

  def test_fingerprints_change_only_for_the_edited_def
    before = FhirBoundary.fingerprints(root: @root)
    substitute(ADAPTER, "klass.new(uri.host, uri.port)", 'klass.new("vendor.example.test", 443)')
    after = FhirBoundary.fingerprints(root: @root)
    assert_equal [ "build_http" ], (before.keys | after.keys).reject { |name| before[name] == after[name] }
  end

  # --- round 3: pinned plumbing (:plumbing) --------------------------------------------------

  # Edits no other rule can see: only the fingerprint catches them.
  def test_edit_inside_execute_http_is_only_plumbing
    substitute(ADAPTER, "uri = URI.parse(url)", 'uri = URI.parse(url.sub("/fhir", "/api/vendor"))')
    result = check
    assert_only_finding result, "execute_http", :plumbing
    assert_includes result.message, "#{ADAPTER}:#{line_of(ADAPTER, 'def execute_http(method, url, body = nil)')}"
  end

  def test_edit_inside_build_http_is_only_plumbing
    substitute(ADAPTER, "klass.new(uri.host, uri.port)", 'klass.new("vendor.example.test", 443)')
    assert_only_finding check, "build_http", :plumbing
  end

  # Other rules may also see these two edits; the fingerprint must report them regardless.
  def assert_plumbing_at(result, method)
    refute result.ok?, "an edit inside pinned plumbing must fail"
    assert_empty result.errors
    assert_includes kinds_at(result, method), :plumbing
    assert_equal [ "#{ADAPTER}##{method}" ], result.findings.map(&:location).uniq
  end

  def test_edit_inside_fhir_read_is_plumbing
    substitute(ADAPTER, FHIR_READ_CALL, 'http_get("#{@base_url}/#{resource_type}/#{id}/_vendor/details")')
    assert_plumbing_at check, "fhir_read"
  end

  def test_edit_inside_next_search_url_is_plumbing
    anchor = "def next_search_url(page, current_url)\n"
    substitute(ADAPTER, anchor, "#{anchor}        return \"\#{@base_url}/api/vendor/page\" if page[\"vendorCursor\"]\n")
    assert_plumbing_at check, "next_search_url"
  end

  # The recorded ID_LOCALS allowance trusts medication_id_from_reference in bundled_medication, so
  # that callee and what it relies on are pinned: loosening the id token check is a finding.
  def test_edit_inside_medication_id_token_is_only_plumbing
    substitute(ADAPTER, '!id.include?("/") && !id.include?("?") && !id.include?("#")',
               '!id.include?("?") && !id.include?("#")')
    assert_findings check, { "medication_id_token?" => %i[plumbing] }
  end

  def test_comment_only_edit_inside_plumbing_is_not_a_finding
    substitute(ADAPTER, BUILD_HTTP_DEF, "#{BUILD_HTTP_DEF}        # synthetic note\n")
    assert_clean check
  end

  def test_whitespace_only_edit_inside_plumbing_is_not_a_finding
    substitute(ADAPTER, "http = klass.new(uri.host, uri.port)", "http   =   klass.new(uri.host,   uri.port)\n")
    assert_clean check
  end

  def test_tampered_recorded_fingerprint_is_only_plumbing_at_that_def
    write_plumbing(recorded_plumbing.merge("build_http" => "0" * 64))
    assert_only_finding check, "build_http", :plumbing
  end

  def test_missing_plumbing_file_is_an_error
    FileUtils.rm_f(File.join(@root, PLUMBING_FILE))
    assert_plumbing_error check
  end

  def test_plumbing_file_with_an_extra_name_is_an_error
    write_plumbing(recorded_plumbing.merge("vendor_flowsheet" => "0" * 64))
    assert_plumbing_error check
  end

  def test_plumbing_file_missing_a_pinned_name_is_an_error
    write_plumbing(recorded_plumbing.except("build_http"))
    assert_plumbing_error check
  end

  def test_plumbing_file_with_a_duplicate_key_is_an_error
    recorded = recorded_plumbing
    File.write(File.join(@root, PLUMBING_FILE), "  build_http: #{recorded.fetch('build_http')}\n", mode: "a")
    assert_plumbing_error check
  end

  def test_plumbing_file_that_is_not_a_mapping_is_an_error
    recorded_plumbing
    File.write(File.join(@root, PLUMBING_FILE), "plumbing: []\n")
    assert_plumbing_error check
  end

  def test_plumbing_file_with_invalid_yaml_is_an_error
    recorded_plumbing
    File.write(File.join(@root, PLUMBING_FILE), "plumbing: {\n  build_http: \"unterminated\n")
    assert_plumbing_error check
  end

  def test_plumbing_file_with_two_yaml_documents_is_an_error
    text = { "plumbing" => recorded_plumbing }.to_yaml
    File.write(File.join(@root, PLUMBING_FILE), "#{text}#{text}")
    assert_plumbing_error check
  end

  def test_pinned_def_missing_from_the_adapter_is_an_error
    substitute(ADAPTER, "def next_link_href(bundle)", "def stock_link_href(bundle)")
    result = check
    refute result.ok?, "a pinned plumbing def that is gone must fail"
    assert(result.errors.any? { |error| error.include?("next_link_href") }, result.message)
  end

  def test_plumbing_errors_are_not_exemptible
    write_plumbing(recorded_plumbing.except("build_http"))
    write_registry("exceptions:\n#{entry('plumbing', method: 'build_http')}")
    assert_plumbing_error check
  end

  def test_registry_entry_can_exempt_a_plumbing_finding
    substitute(ADAPTER, "klass.new(uri.host, uri.port)", 'klass.new("vendor.example.test", 443)')
    write_registry("exceptions:\n#{entry('plumbing', method: 'build_http')}")
    assert_clean check
  end

  def test_registry_entry_can_exempt_a_state_finding
    inject("def vendor_note(id)\n  @vendor_client.flowsheet(id)\nend\n")
    write_registry("exceptions:\n#{entry('state', method: 'vendor_note')}")
    assert_clean check
  end

  # --- round 3: one rule per snippet ---------------------------------------------------------
  # scenario => [ { "method" => exact kinds }, code ]. Nothing else may be reported anywhere, so
  # removing the rule under test turns the scenario green-to-red on its own.

  # Injected into the re-opened Corvid::Adapters::FhirAdapter ("(top)" is its class body).
  ROUND_THREE_INJECTED = {
    # A def named like plumbing or a FHIR wrapper, anywhere but its one instance def.
    "singleton_execute_http" => [ { "execute_http" => %i[plumbing] }, <<~BODY ],
      def self.execute_http(*)
        nil
      end
    BODY
    "singleton_http_get" => [ { "http_get" => %i[plumbing] }, <<~BODY ],
      def self.http_get(u)
        u
      end
    BODY
    "singleton_http_get_is_not_the_allowed_caller" => [ { "http_get" => %i[plumbing request_sink] }, <<~BODY ],
      def self.http_get(url)
        execute_http(:get, url)
      end
    BODY
    "build_http_in_singleton_class" => [ { "build_http" => %i[plumbing] }, <<~BODY ],
      class << self
        def build_http(uri)
          uri
        end
      end
    BODY
    "second_definition_of_http_get" => [ { "http_get" => %i[plumbing] }, <<~BODY ],
      def http_get(url)
        execute_http(:get, url)
      end
    BODY
    "wrapper_named_def_in_a_block" => [ { "clinical_search" => %i[plumbing resource_type] }, <<~BODY ],
      tap do
        def clinical_search(resource_type, id)
          fhir_read(resource_type, id)
        end
      end
    BODY
    "super_in_a_def_named_like_plumbing" => [ { "http_get" => %i[dynamic_dispatch plumbing] }, <<~BODY ],
      def self.http_get(url)
        super
      end
    BODY

    # :state
    "http_verb_on_an_unlisted_ivar" => [ { "vendor_flowsheet" => %i[state transport] }, <<~'BODY' ],
      def vendor_flowsheet(id)
        @vendor_client.get("/api/vendor/flowsheets/#{id}")
      end
    BODY
    "call_on_an_unlisted_ivar" => [ { "vendor_note" => %i[state] }, <<~BODY ],
      def vendor_note(id)
        @vendor_client.flowsheet(id)
      end
    BODY
    "read_of_an_unlisted_ivar" => [ { "vendor_peek" => %i[state] }, <<~BODY ],
      def vendor_peek
        @vendor_client
      end
    BODY
    "token_source_call_with_an_argument" => [ { "vendor_token" => %i[state] }, <<~BODY ],
      def vendor_token
        @token_source.call("/api/vendor")
      end
    BODY
    "default_headers_index_write" => [ { "vendor_header" => %i[state] }, <<~BODY ],
      def vendor_header
        @default_headers["X-Vendor-Api"] = "1"
      end
    BODY
    "default_headers_merge_bang" => [ { "vendor_header" => %i[state] }, <<~BODY ],
      def vendor_header
        @default_headers.merge!("X-Vendor-Api" => "1")
      end
    BODY
    "listed_ivar_written_outside_initialize" => [ { "vendor_proxy" => %i[state] }, <<~BODY ],
      def vendor_proxy
        @proxy_uri = 1
      end
    BODY
    "listed_ivar_or_write" => [ { "vendor_ca" => %i[state] }, <<~BODY ],
      def vendor_ca
        @ca_file ||= "vendor.pem"
      end
    BODY
    "listed_ivar_and_write" => [ { "vendor_ca" => %i[state] }, <<~BODY ],
      def vendor_ca
        @ca_path &&= "vendor"
      end
    BODY
    "listed_ivar_operator_write" => [ { "vendor_timeout" => %i[state] }, <<~BODY ],
      def vendor_timeout
        @read_timeout += 1
      end
    BODY
    "listed_ivar_multiple_assignment" => [ { "vendor_timeout" => %i[state] }, <<~BODY ],
      def vendor_timeout
        @open_timeout, other = 1, 2
        other
      end
    BODY
    "global_variable_read" => [ { "vendor_global" => %i[state] }, <<~BODY ],
      def vendor_global
        $vendor_client.flowsheet(1)
      end
    BODY
    "global_variable_write" => [ { "vendor_global" => %i[state] }, <<~BODY ],
      def vendor_global
        $vendor_client = 1
      end
    BODY
    "attr_writer" => [ { "(top)" => %i[state] }, "attr_writer :proxy_uri\n" ],
    "attr_accessor" => [ { "(top)" => %i[state] }, "attr_accessor :read_timeout\n" ],
    "attr" => [ { "(top)" => %i[state] }, "attr :read_timeout\n" ],
    "attr_reader_of_an_unlisted_ivar" => [ { "(top)" => %i[state] }, "attr_reader :vendor_client\n" ],

    # :transport
    "http_verb_on_a_parameter" => [ { "vendor_flowsheets" => %i[transport] }, <<~'BODY' ],
      def vendor_flowsheets(client, id)
        client.get("/api/vendor/#{id}")
      end
    BODY
    "http_verb_on_a_reader_result" => [ { "vendor_flowsheets" => %i[transport] }, <<~BODY ],
      def vendor_flowsheets
        vendor_client.get("/x")
      end
    BODY
    "http_verb_on_a_namespace_reader" => [ { "vendor_flowsheets" => %i[transport] }, <<~BODY ],
      def vendor_flowsheets
        Corvid.vendor_client.post("/x", "{}")
      end
    BODY
    "http_verb_on_self" => [ { "vendor_flowsheets" => %i[transport] }, <<~BODY ],
      def vendor_flowsheets
        self.get("/x")
      end
    BODY
    "request_outside_execute_http" => [ { "vendor_send" => %i[transport] }, <<~BODY ],
      def vendor_send(http, request)
        http.request(request)
      end
    BODY
    "read_on_a_uri_parse_result" => [ { "vendor_read" => %i[transport] }, <<~BODY ],
      def vendor_read(url)
        URI.parse(url).read
      end
    BODY
    "system_with_self_receiver" => [ { "vendor_shell" => %i[transport] }, <<~BODY ],
      def vendor_shell
        self.system("vendor-cli")
      end
    BODY
    "spawn_with_self_receiver" => [ { "vendor_shell" => %i[transport] }, <<~BODY ],
      def vendor_shell
        self.spawn("vendor-cli")
      end
    BODY
    "net_http_read_outside_build_http" => [ { "vendor_class" => %i[transport] }, <<~BODY ],
      def vendor_class
        Net::HTTP
      end
    BODY

    # :endpoint (id arguments)
    "id_from_a_local" => [ { "vendor_flowsheet" => %i[endpoint] }, <<~'BODY' ],
      def vendor_flowsheet(id)
        path = "#{id}/vendor/flowsheets"
        fhir_read("Patient", path)
      end
    BODY
    "id_from_a_reassigned_parameter" => [ { "vendor_x" => %i[endpoint] }, <<~'BODY' ],
      def vendor_x(id)
        id = "#{id}/_vendor"
        fhir_read("Medication", id)
      end
    BODY
    "update_id_from_a_local" => [ { "vendor_update" => %i[endpoint] }, <<~'BODY' ],
      def vendor_update(id)
        path = "#{id}/_vendor"
        fhir_update("Patient", path, {})
      end
    BODY
    "id_through_a_forwarding_def" => [ { "vendor_v" => %i[endpoint] }, <<~'BODY' ],
      def vendor_v(id)
        verification_patient_read("#{id}/vendor/flowsheets")
      end
    BODY
    "id_from_a_method_call" => [ { "vendor_ref" => %i[endpoint] }, <<~BODY ],
      def vendor_ref(ref)
        fhir_read("Patient", ref.identifier)
      end
    BODY
    "id_from_an_index" => [ { "vendor_row" => %i[endpoint] }, <<~BODY ],
      def vendor_row(row)
        fhir_read("Patient", row["id"])
      end
    BODY
    "id_from_a_reassigned_block_parameter" => [ { "vendor_ids" => %i[endpoint] }, <<~'BODY' ],
      def vendor_ids(ids)
        ids.map do |i|
          i = "#{i}/_vendor"
          fhir_read("Patient", i)
        end
      end
    BODY

    # :constant
    "constant_path_write_under_an_undefined_parent" => [ { "(top)" => %i[constant] }, "Process::MARK = 1\n" ],
    "segments_that_are_not_a_defined_full_name" => [ { "vendor_c" => %i[constant] }, <<~BODY ],
      def vendor_c(id)
        Corvid::Base
      end
    BODY
    "dynamic_path_on_an_allowed_constant" => [ { "vendor_c" => %i[constant] }, <<~BODY ],
      def vendor_c
        n = URI
        n::Generic
      end
    BODY
    "dynamic_path_on_net" => [ { "vendor_c" => %i[constant] }, <<~BODY ],
      def vendor_c
        n = Net
        n::HTTP
      end
    BODY

    # :dynamic_dispatch
    "constantize" => [ { "vendor_k" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_k
        "VendorSdk::Client".constantize
      end
    BODY
    "safe_constantize" => [ { "vendor_k" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_k
        "VendorSdk::Client".safe_constantize
      end
    BODY
    "const_get" => [ { "vendor_k" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_k
        Corvid.const_get("Adapters")
      end
    BODY
    "const_set" => [ { "vendor_k" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_k
        Corvid.const_set("VENDOR", 1)
      end
    BODY
    "const_source_location" => [ { "vendor_k" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_k
        Corvid.const_source_location("Adapters")
      end
    BODY
    "include_with_an_argument" => [ { "(top)" => %i[dynamic_dispatch] }, "include Corvid\n" ],
    "extend_with_an_argument" => [ { "(top)" => %i[dynamic_dispatch] }, "extend Corvid\n" ],
    "prepend_with_an_argument" => [ { "(top)" => %i[dynamic_dispatch] }, "prepend Corvid\n" ],
    "prepend_module_new" => [ { "(top)" => %i[constant dynamic_dispatch] }, "prepend Module.new\n" ],
    "binding" => [ { "vendor_b" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_b
        binding
      end
    BODY
    "binding_local_variable_set" => [ { "vendor_b" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_b(url)
        binding.local_variable_set(:url, "x")
      end
    BODY
    "local_variable_get" => [ { "vendor_b" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_b(scope)
        scope.local_variable_get(:url)
      end
    BODY
    "block_pass_of_a_sink_symbol" => [ { "vendor_d" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_d
        [ 1 ].each(&:http_get)
      end
    BODY
    "public_method_of_a_harmless_name" => [ { "vendor_d" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_d
        public_method(:to_s)
      end
    BODY
    "instance_variable_set" => [ { "vendor_d" => %i[dynamic_dispatch endpoint] }, <<~BODY ],
      def vendor_d
        instance_variable_set(:@base_url, "x")
      end
    BODY
    "instance_variable_get" => [ { "vendor_d" => %i[dynamic_dispatch] }, <<~BODY ],
      def vendor_d
        instance_variable_get(:@base_url)
      end
    BODY

    # Round 4 (A) reverses round 3 here: a block parameter is no longer an acceptable id.
    "block_parameter_as_id" => [ { "ok_ids" => %i[endpoint] }, <<~BODY ],
      def ok_ids(ids)
        ids.map { |i| fhir_read("Patient", i) }
      end
    BODY

    # Wrapper calls are checked whatever their receiver.
    "wrapper_called_on_a_receiver" => [ { "vendor_recv" => %i[resource_type] }, <<~BODY ]
      def vendor_recv(id)
        me = self
        me.fhir_read("VendorFlowsheet", id)
      end
    BODY
  }.freeze

  # Appended at the top level of the copied adapter file, outside FhirAdapter.
  ROUND_THREE_APPENDED = {
    "forward_declared_class" => [ { "(top)" => %i[constant] }, "class VendorClient; end\n" ],
    "forward_declared_module" => [ { "(top)" => %i[constant] }, "module VendorSdk; end\n" ],
    "class_new_assigned_to_a_constant" => [ { "(top)" => %i[constant] }, "VendorClient = Class.new\n" ],
    "lexically_mis_nested_adapter_class" => [ { "(top)" => %i[constant] }, <<~RUBY ],
      module Corvid
        class Corvid::Adapters::FhirAdapter
        end
      end
    RUBY
    "unlisted_class_inside_an_allowed_namespace" => [ { "(top)" => %i[constant] }, <<~RUBY ],
      module Corvid
        module Adapters
          class VendorAdapter < FhirAdapter
          end
        end
      end
    RUBY
    "build_http_in_an_allowed_module" => [ { "build_http" => %i[plumbing] }, <<~RUBY ],
      module Corvid
        module Adapters
          def build_http(uri)
            uri
          end
        end
      end
    RUBY
    "execute_http_in_another_allowed_class" => [ { "execute_http" => %i[plumbing request_sink] }, <<~RUBY ],
      module Corvid
        module Adapters
          class Base
            def execute_http(uri)
              build_http(uri)
            end
          end
        end
      end
    RUBY
    "wrapper_named_def_in_an_allowed_module" => [ { "clinical_search" => %i[plumbing resource_type] }, <<~RUBY ],
      module Corvid
        module Adapters
          def clinical_search(resource_type, id)
            fhir_read(resource_type, id)
          end
        end
      end
    RUBY
    "build_http_in_a_vendor_module" => [ { "(top)" => %i[constant], "build_http" => %i[plumbing] }, <<~RUBY ],
      module VendorP
        def build_http(uri)
          uri
        end
      end
    RUBY
    "execute_http_in_a_vendor_class" => [ { "(top)" => %i[constant],
                                           "execute_http" => %i[plumbing request_sink] }, <<~RUBY ]
      class VendorQ
        def execute_http(uri)
          build_http(uri)
        end
      end
    RUBY
  }.freeze

  ROUND_THREE_INJECTED.each do |name, (expected, body)|
    define_method("test_r3_#{name}") do
      inject(body)
      assert_findings check, expected
    end
  end

  ROUND_THREE_APPENDED.each do |name, (expected, code)|
    define_method("test_r3_#{name}") do
      append(ADAPTER, "\n#{code}")
      assert_findings check, expected
    end
  end

  HTTP_VERBS = %w[get post put patch head options request request_get request_post request_put
                  request_head send_request start read].freeze
  PROCESS_VERBS = %w[system exec spawn fork syscall].freeze
  ROUND_TWO_DYNAMIC_CALLS = %w[alias_method instance_method public_instance_method public_method
                               singleton_method bind bind_call to_proc instance_variable_get
                               define_singleton_method class_exec module_exec remove_method undef_method
                               method_missing respond_to_missing?].freeze

  HTTP_VERBS.each do |verb|
    define_method("test_r3_#{verb}_on_a_parameter_is_only_transport") do
      inject("def vendor_verb(client)\n  client.#{verb}(\"/api/vendor\")\nend\n")
      assert_only_finding check, "vendor_verb", :transport
    end
  end

  PROCESS_VERBS.each do |verb|
    define_method("test_r3_self_#{verb}_is_only_transport") do
      inject("def vendor_shell\n  self.#{verb}(\"vendor-cli\")\nend\n")
      assert_only_finding check, "vendor_shell", :transport
    end
  end

  ROUND_TWO_DYNAMIC_CALLS.each do |name|
    define_method("test_r3_#{name.delete('?')}_call_is_only_dynamic_dispatch") do
      inject("def vendor_d(target)\n  target.#{name}(:to_s)\nend\n")
      assert_only_finding check, "vendor_d", :dynamic_dispatch
    end
  end

  def test_r3_plumbing_named_def_in_another_generic_file_is_only_plumbing
    append("lib/corvid/fhir_reference.rb", "\nmodule Corvid\n  def http_get(url)\n    url\n  end\nend\n")
    assert_findings check, { "http_get" => %i[plumbing] }, file: "lib/corvid/fhir_reference.rb"
  end

  # The sink call keeps its allowed caller; only the receiver (and the edit itself) is new.
  def test_r3_sink_called_on_a_receiver_inside_its_allowed_caller
    substitute(ADAPTER, "response = #{FHIR_READ_CALL}", "response = itself.#{FHIR_READ_CALL}")
    assert_findings check, { "fhir_read" => %i[plumbing request_sink] }
  end

  def test_r3_base_url_or_write_outside_initialize_is_state
    inject("def repoint\n  @base_url ||= \"https://vendor.example.test/api\"\nend\n")
    assert_base_url_write check, "repoint"
  end

  # --- round 3: what stays clean -------------------------------------------------------------

  ROUND_THREE_CLEAN = {
    "forwarded_parameter_as_id" => <<~BODY,
      def ok_patient(patient_identifier)
        verification_patient_read(patient_identifier)
      end
    BODY
    "recorded_token_source_call" => <<~BODY,
      def ok_token
        @token_source.call
      end
    BODY
    "attr_reader_of_a_listed_ivar" => "attr_reader :read_timeout\n",
    "include_predicate" => <<~BODY,
      def ok_member(names, name)
        names.include?(name)
      end
    BODY
    "constants_resolved_lexically_to_defined_full_names" => <<~BODY
      def ok_constants
        [ Corvid::FhirReference, FhirReference, Adapters::Base, TokenSourceError ]
      end
    BODY
  }.freeze

  ROUND_THREE_CLEAN.each do |name, body|
    define_method("test_r3_#{name}_is_clean") do
      inject(body)
      assert_clean check
    end
  end

  # --- round 3: robustness -------------------------------------------------------------------

  def test_today_given_as_datetime_is_an_error
    result = check(today: DateTime.new(2026, 12, 12))
    refute result.ok?, "today must be exactly a Date"
    refute_empty result.errors
    assert_empty result.findings
  end

  def test_registry_with_two_yaml_documents_is_an_error
    write_registry("#{EMPTY_REGISTRY}---\n#{EMPTY_REGISTRY}")
    assert_registry_error check
  end

  def test_registry_with_a_second_document_holding_entries_is_an_error
    inject(VENDOR_FLOWSHEET)
    write_registry("#{EMPTY_REGISTRY}---\n#{flowsheet_registry}")
    assert_registry_error check
  end

  # Nesting deep enough to exhaust the stack (or the parser's own limit) while one file is read.
  def test_exception_while_scanning_one_file_is_an_error_naming_it
    append("lib/corvid/fhir_reference.rb", "\nDEEP = #{'[' * 5000}1#{']' * 5000}\n")
    result = check
    refute result.ok?, "a file that cannot be scanned must fail, not be skipped"
    assert(result.errors.any? { |error| error.include?("lib/corvid/fhir_reference.rb") }, result.message)
  end

  # --- round 4: helpers ----------------------------------------------------------------------

  BASE = "lib/corvid/adapters/base.rb"
  REFERENCE = "lib/corvid/fhir_reference.rb"

  # Re-opens Corvid::Adapters::Base at the end of a copied file and adds the given method(s).
  def inject_base(body, rel: BASE)
    indented = body.lines.map { |line| line.strip.empty? ? line : "      #{line}" }.join
    append(rel, "\nmodule Corvid\n  module Adapters\n    class Base\n#{indented}    end\n  end\nend\n")
  end

  # A constant has no def to be reported at: the contract does not say whether its :plumbing
  # finding sits at the class body or under the constant's name, so either is accepted, and
  # nothing else may be reported anywhere.
  def assert_constant_plumbing(result, constant)
    refute result.ok?, "expected a plumbing finding for #{constant}"
    assert_empty result.errors
    assert_equal [ :plumbing ], result.findings.map(&:kind).uniq
    assert_empty result.findings.map(&:location).uniq - [ "#{ADAPTER}#(top)", "#{ADAPTER}##{constant}" ]
  end

  # --- round 4 (B): the pinned closure -------------------------------------------------------

  def test_r4_pinned_names_closes_over_called_defs_and_read_constants
    names = FhirBoundary.pinned_names(root: REPO_ROOT)
    assert_equal names.uniq, names
    assert_empty PINNED_PLUMBING - names, "PLUMBING stays the root list"
    %w[credentialed? bundle_links MAX_SEARCH_PAGES SEARCH_REJECTED].each { |name| assert_includes names, name }
    # Transitive: fhir_read -> unreadable_medication_id? -> fhir_id? -> FHIR_ID, and
    # execute_http -> credentialed? -> preset_authorization_header?.
    %w[unreadable_medication_id? fhir_id? FHIR_ID preset_authorization_header?].each do |name|
      assert_includes names, name
    end
    # Callers of plumbing are not pinned, only what plumbing calls and reads.
    refute_includes names, "find_patient"
  end

  def test_r4_fingerprints_cover_exactly_the_pinned_names
    assert_equal FhirBoundary.pinned_names(root: REPO_ROOT).sort, FhirBoundary.fingerprints(root: REPO_ROOT).keys.sort
    assert_equal FhirBoundary.pinned_names(root: @root).sort, recorded_plumbing.keys.sort
  end

  def test_r4_constant_fingerprint_is_the_sha_of_its_write_tokens
    assert_equal Digest::SHA256.hexdigest("MAX_SEARCH_PAGES = 100"),
                 FhirBoundary.fingerprints(root: REPO_ROOT)["MAX_SEARCH_PAGES"]
  end

  def test_r4_fingerprints_change_only_for_the_edited_constant
    before = FhirBoundary.fingerprints(root: @root)
    substitute(ADAPTER, "MAX_SEARCH_PAGES = 100", "MAX_SEARCH_PAGES = 100_000")
    after = FhirBoundary.fingerprints(root: @root)
    assert_equal [ "MAX_SEARCH_PAGES" ], (before.keys | after.keys).reject { |name| before[name] == after[name] }
  end

  # Edits no other rule can see, in helpers the round-3 root list did not pin.
  def test_r4_edit_inside_credentialed_is_only_plumbing
    substitute(ADAPTER, "!@token_source.nil? || ", "false || ")
    assert_findings check, { "credentialed?" => %i[plumbing] }
  end

  def test_r4_edit_inside_bundle_links_is_only_plumbing
    substitute(ADAPTER, "return [] if links.nil?", "return [] unless links")
    assert_findings check, { "bundle_links" => %i[plumbing] }
  end

  def test_r4_edit_of_a_pinned_constant_is_plumbing
    substitute(ADAPTER, "MAX_SEARCH_PAGES = 100", "MAX_SEARCH_PAGES = 100_000")
    assert_constant_plumbing check, "MAX_SEARCH_PAGES"
  end

  def test_r4_plumbing_file_missing_a_closure_def_is_an_error
    recorded = recorded_plumbing
    assert_includes recorded.keys, "credentialed?"
    write_plumbing(recorded.except("credentialed?"))
    assert_plumbing_error check
  end

  def test_r4_plumbing_file_missing_a_closure_constant_is_an_error
    recorded = recorded_plumbing
    assert_includes recorded.keys, "SEARCH_REJECTED"
    write_plumbing(recorded.except("SEARCH_REJECTED"))
    assert_plumbing_error check
  end

  def test_r4_tampered_fingerprint_of_a_closure_def_is_only_plumbing
    recorded = recorded_plumbing
    assert_includes recorded.keys, "bundle_links"
    write_plumbing(recorded.merge("bundle_links" => "0" * 64))
    assert_findings check, { "bundle_links" => %i[plumbing] }
  end

  # A second write of a constant of the adapter, pinned (FHIR_ID) or not (CPT_SYSTEM).
  def test_r4_pinned_constant_written_twice_is_plumbing
    inject("FHIR_ID = /.*/\n")
    assert_constant_plumbing check, "FHIR_ID"
  end

  def test_r4_unpinned_constant_written_twice_is_plumbing
    inject("CPT_SYSTEM = \"urn:example:vendor\"\n")
    assert_constant_plumbing check, "CPT_SYSTEM"
  end

  def test_r4_base_def_defined_twice_is_only_plumbing
    inject_base("def get_site_params\n  {}\nend\n")
    assert_findings check, { "get_site_params" => %i[plumbing] }, file: BASE
  end

  # The second definition is in another file. Whether the first one is reported too is not
  # specified, so only the kind, the def name and the second location are pinned.
  def test_r4_base_def_redefined_from_another_generic_file_is_plumbing
    inject_base("def get_site_params\n  {}\nend\n", rel: REFERENCE)
    result = check
    refute result.ok?, "a def of Base defined twice across the generic path must fail"
    assert_empty result.errors
    assert_equal [ :plumbing ], result.findings.map(&:kind).uniq
    assert_equal [ "get_site_params" ], result.findings.map(&:method).uniq
    assert_includes result.findings.map(&:location), "#{REFERENCE}#get_site_params"
  end

  # --- round 4: one rule per snippet ---------------------------------------------------------
  # scenario => [ { "method" => exact kinds }, code ], injected into the re-opened FhirAdapter.

  ROUND_FOUR_INJECTED = {
    # (A) forwarders: the argument bound to a forwarded parameter is an id position.
    "keyword_forwarder_call_site" => [ { "vendor_flowsheet" => %i[endpoint] }, <<~'BODY' ],
      def read_patient_document(patient_identifier:)
        fhir_read("Patient", patient_identifier)
      end

      def vendor_flowsheet(pid)
        read_patient_document(patient_identifier: "#{pid}/flowsheets/vitals")
      end
    BODY
    "interpolating_forwarder_call_site" => [ { "v" => %i[endpoint] }, <<~'BODY' ],
      def read_patient_raw(id)
        fhir_read("Patient", "#{id}")
      end

      def v(pid)
        read_patient_raw("#{pid}/vendor/flowsheets")
      end
    BODY
    "operation_suffix_forwarder_call_site" => [ { "ve" => %i[endpoint] }, <<~'BODY' ],
      def ok_everything(id)
        fhir_read("Patient", "#{id}/$everything")
      end

      def ve(pid)
        ok_everything("#{pid}/_vendor")
      end
    BODY
    "transitive_forwarder_call_site" => [ { "vt" => %i[endpoint] }, <<~'BODY' ],
      def read_one(id)
        find_patient(id)
      end

      def vt(pid)
        read_one("#{pid}/_vendor/flowsheets")
      end
    BODY
    "forwarder_called_on_a_receiver" => [ { "vo" => %i[endpoint] }, <<~'BODY' ],
      def vo(other, pid)
        other.find_patient("#{pid}/_vendor/flowsheets")
      end
    BODY
    "splat_at_a_forwarder_call_site" => [ { "vs" => %i[endpoint] }, <<~BODY ],
      def vs(*a)
        find_patient(*a)
      end
    BODY
    "double_splat_at_a_forwarder_call_site" => [ { "vs" => %i[endpoint] }, <<~BODY ],
      def vs(**o)
        find_patient(**o)
      end
    BODY
    "block_pass_at_a_forwarder_call_site" => [ { "vs" => %i[endpoint] }, <<~BODY ],
      def vs(id, &blk)
        find_patient(id, &blk)
      end
    BODY
    "argument_forwarding_at_a_forwarder_call_site" => [ { "vs" => %i[endpoint] }, <<~BODY ],
      def vs(...)
        find_patient(...)
      end
    BODY

    # (A) parameters that are not required positional or required keyword.
    "positional_default_as_id" => [ { "vr" => %i[endpoint] }, <<~'BODY' ],
      def vr(pid, id = "#{pid}/_vendor/flowsheets")
        fhir_read("Patient", id)
      end
    BODY
    "keyword_default_as_id" => [ { "vr" => %i[endpoint] }, <<~'BODY' ],
      def vr(pid, id: "#{pid}/_vendor/flowsheets")
        fhir_read("Patient", id)
      end
    BODY
    "optional_positional_with_a_nil_default_as_id" => [ { "vr" => %i[endpoint] }, <<~BODY ],
      def vr(id = nil)
        fhir_read("Patient", id)
      end
    BODY
    "optional_keyword_with_a_nil_default_as_id" => [ { "vr" => %i[endpoint] }, <<~BODY ],
      def vr(id: nil)
        fhir_read("Patient", id)
      end
    BODY
    "rest_parameter_elements_as_id" => [ { "vr" => %i[endpoint] }, <<~BODY ],
      def vr(*ids)
        ids.map { |i| fhir_read("Patient", i) }
      end
    BODY
    "rest_parameter_as_id" => [ { "vr" => %i[endpoint] }, <<~BODY ],
      def vr(*ids)
        fhir_read("Patient", ids)
      end
    BODY
    "keyword_rest_parameter_as_id" => [ { "vr" => %i[endpoint] }, <<~BODY ],
      def vr(**opts)
        fhir_read("Patient", opts)
      end
    BODY
    "post_parameter_as_id" => [ { "vr" => %i[endpoint] }, <<~BODY ],
      def vr(*rest, id)
        rest
        fhir_read("Patient", id)
      end
    BODY
    "block_parameter_of_the_def_as_id" => [ { "vr" => %i[endpoint] }, <<~BODY ],
      def vr(&id)
        fhir_read("Patient", id)
      end
    BODY

    # (A) block, lambda, numbered and `it` parameters.
    "block_over_a_built_list" => [ { "vl" => %i[endpoint] }, <<~'BODY' ],
      def vl(pid)
        %w[a b].map { |k| "#{pid}/x/#{k}" }.filter_map { |id| fhir_read("Patient", id) }
      end
    BODY
    "lambda_parameter_as_id" => [ { "vl" => %i[endpoint] }, <<~BODY ],
      def vl
        ->(id) { fhir_read("Patient", id) }
      end
    BODY
    "numbered_block_parameter_as_id" => [ { "vl" => %i[endpoint] }, <<~BODY ],
      def vl(ids)
        ids.map { fhir_read("Patient", _1) }
      end
    BODY
    "it_block_parameter_as_id" => [ { "vl" => %i[endpoint] }, <<~BODY ],
      def vl(ids)
        ids.map { fhir_read("Patient", it) }
      end
    BODY
    "block_parameter_shadowing_a_required_parameter_as_id" => [ { "vl" => %i[endpoint] }, <<~BODY ],
      def vl(id)
        [ id ].map { |id| fhir_read("Patient", id) }
      end
    BODY

    # (A) literals and interpolations.
    "composite_interpolation_as_id" => [ { "patient_sub" => %i[endpoint] }, <<~'BODY' ],
      def patient_sub(id, suffix)
        fhir_read("Patient", "#{id}#{suffix}")
      end
    BODY
    "string_literal_as_id" => [ { "vi" => %i[endpoint] }, <<~BODY ],
      def vi
        fhir_read("Patient", "vendor-flowsheets")
      end
    BODY
    "listed_ivar_as_id" => [ { "vi" => %i[endpoint] }, <<~BODY ],
      def vi
        fhir_read("Patient", @bearer_token)
      end
    BODY
    "operation_suffix_alone_as_id" => [ { "vi" => %i[endpoint] }, <<~'BODY' ],
      def vi
        fhir_read("Patient", "/$everything")
      end
    BODY
    "static_prefix_before_the_id" => [ { "vi" => %i[endpoint] }, <<~'BODY' ],
      def vi(id)
        fhir_read("Patient", "vendor-#{id}")
      end
    BODY
    "standard_operation_followed_by_more_path" => [ { "vi" => %i[endpoint] }, <<~'BODY' ],
      def vi(id)
        fhir_read("Patient", "#{id}/$everything/../x")
      end
    BODY
    "standard_operation_followed_by_a_query" => [ { "vi" => %i[endpoint] }, <<~'BODY' ],
      def vi(id)
        fhir_read("Patient", "#{id}/$everything?_vendor=1")
      end
    BODY
    "history_suffix_as_id" => [ { "vi" => %i[endpoint] }, <<~'BODY' ],
      def vi(id)
        fhir_read("Patient", "#{id}/_history")
      end
    BODY
    "embedded_part_after_the_operation_suffix" => [ { "vi" => %i[endpoint] }, <<~'BODY' ],
      def vi(id, other)
        fhir_read("Patient", "#{id}/$everything#{other}")
      end
    BODY

    # (B) every instance def of the adapter exists once; no singleton defs on a constant.
    "redefined_credentialed" => [ { "credentialed?" => %i[plumbing] }, <<~BODY ],
      def credentialed?
        false
      end
    BODY
    "redefined_bundle_links" => [ { "bundle_links" => %i[plumbing] }, <<~BODY ],
      def bundle_links(bundle)
        []
      end
    BODY
    "redefined_unpinned_adapter_def" => [ { "format_human_name" => %i[plumbing] }, <<~BODY ],
      def format_human_name(name_hash)
        name_hash
      end
    BODY
    "singleton_def_on_an_external_constant" => [ { "join" => %i[plumbing] }, <<~BODY ],
      def URI.join(*)
        "x"
      end
    BODY
    "singleton_def_on_a_namespace_constant" => [ { "vendor_x" => %i[plumbing] }, <<~BODY ],
      def Corvid.vendor_x
        nil
      end
    BODY

    # (C) transport.
    "backtick_method_on_self" => [ { "vx" => %i[transport] }, <<~BODY ],
      def vx
        self.`("vendor-cli")
      end
    BODY
    "backtick_method_on_kernel" => [ { "vx" => %i[constant transport] }, <<~BODY ],
      def vx
        Kernel.`("vendor-cli")
      end
    BODY
    "http_verb_as_an_or_write_target" => [ { "vx" => %i[transport] }, <<~BODY ],
      def vx(client)
        client.get ||= 1
      end
    BODY
    "http_verb_as_an_and_write_target" => [ { "vx" => %i[transport] }, <<~BODY ],
      def vx(client)
        client.read &&= 1
      end
    BODY
    "http_verb_as_an_operator_write_target" => [ { "vx" => %i[transport] }, <<~BODY ],
      def vx(client)
        client.post += 1
      end
    BODY
    "block_pass_read_over_built_uris" => [ { "vx" => %i[transport] }, <<~BODY ],
      def vx
        [ URI("https://vendor.example.test/x") ].map(&:read)
      end
    BODY

    # (C) dispatch.
    "delegate_with_a_string" => [ { "(top)" => %i[dynamic_dispatch] }, %(delegate "http_get", to: :x\n) ],
    "public_with_a_sink_string" => [ { "(top)" => %i[dynamic_dispatch] }, %(public "http_get"\n) ],
    "refine_with_a_block" => [ { "(top)" => %i[dynamic_dispatch] }, "refine String do end\n" ],

    # (C) a second adapter on another base URL.
    "second_adapter_from_the_full_constant" => [ { "vn" => %i[endpoint] }, <<~BODY ],
      def vn
        Corvid::Adapters::FhirAdapter.new(base_url: "https://vendor.example.test/api")
      end
    BODY
    "second_adapter_from_the_lexical_constant" => [ { "vn" => %i[endpoint] }, <<~BODY ],
      def vn
        FhirAdapter.new(base_url: "https://vendor.example.test/api")
      end
    BODY
    "second_adapter_from_self_class_new" => [ { "vn" => %i[endpoint] }, <<~BODY ],
      def vn
        self.class.new(base_url: "x")
      end
    BODY
    "second_adapter_from_self_class_allocate" => [ { "vn" => %i[endpoint] }, <<~BODY ],
      def vn
        self.class.allocate
      end
    BODY

    # (D) state.
    "listed_ivar_copied_to_a_local" => [ { "vh" => %i[state] }, <<~BODY ],
      def vh
        headers = @default_headers
        headers
      end
    BODY
    "class_variable_write" => [ { "vc" => %i[state] }, <<~BODY ],
      def vc
        @@vendor_url = "x"
      end
    BODY
    "class_variable_read" => [ { "vc" => %i[state] }, <<~BODY ],
      def vc
        @@vendor_url
      end
    BODY

    # (E) rules the round-3 mutation run left unpinned.
    "def_method_missing" => [ { "method_missing" => %i[dynamic_dispatch] }, <<~BODY ],
      def method_missing(name, *args)
        [ name, args ]
      end
    BODY
    "undef_of_a_harmless_name" => [ { "(top)" => %i[dynamic_dispatch] }, "undef to_s\n" ],
    "alias_of_a_global_variable" => [ { "(top)" => %i[dynamic_dispatch state] },
                                      "alias $vendor_new $vendor_old\n" ],
    "default_headers_index_or_write" => [ { "vendor_header" => %i[state] }, <<~BODY ],
      def vendor_header
        @default_headers["X"] ||= "1"
      end
    BODY
    "sink_url_from_a_reassigned_parameter" => [ { "vu" => %i[endpoint request_sink] }, <<~BODY ],
      def vu(url)
        url = "https://vendor.example.test/x"
        http_get(url)
      end
    BODY
    "sink_url_from_a_block_parameter_shadowing_the_parameter" => [ { "vu" => %i[endpoint request_sink] }, <<~BODY ],
      def vu(url)
        [ "https://vendor.example.test/x" ].each { |url| http_get(url) }
      end
    BODY
    "io_popen" => [ { "vx" => %i[constant transport] }, <<~BODY ]
      def vx
        IO.popen("vendor-cli")
      end
    BODY
  }.freeze

  # Appended at the top level of the copied adapter file, outside FhirAdapter.
  ROUND_FOUR_APPENDED = {
    "dynamic_class_name" => [ { "(top)" => %i[constant] }, "class self::VendorClient; end\n" ],
    "dynamic_module_name" => [ { "(top)" => %i[constant] }, "module self::VendorSdk; end\n" ],
    # Each require rule alone: the names are allowlisted, so only load/autoload itself can fire.
    "load_of_an_allowlisted_name" => [ { "(top)" => %i[require] }, %(load "json"\n) ],
    "autoload_of_an_allowlisted_name" => [ { "(top)" => %i[require] }, %(autoload "json", "json"\n) ],
    "require_with_a_non_literal_argument" => [ { "(top)" => %i[require] }, %(require "js" + "on"\n) ],
    "require_relative_with_a_non_literal_argument" => [ { "(top)" => %i[require] },
                                                        %(require_relative "js" + "on"\n) ]
  }.freeze

  ROUND_FOUR_INJECTED.each do |name, (expected, body)|
    define_method("test_r4_#{name}") do
      inject(body)
      assert_findings check, expected
    end
  end

  ROUND_FOUR_APPENDED.each do |name, (expected, code)|
    define_method("test_r4_#{name}") do
      append(ADAPTER, "\n#{code}")
      assert_findings check, expected
    end
  end

  # (A) a required parameter that receives a mutating call is no longer the caller's id.
  MUTATING_CALLS = {
    "shovel" => [ 'id << "/_vendor"', %i[endpoint] ],
    "concat" => [ 'id.concat("/_vendor")', %i[endpoint] ],
    "insert" => [ 'id.insert(-1, "/_vendor")', %i[endpoint] ],
    # `prepend` with an argument is :dynamic_dispatch on any receiver since round 3.
    "prepend" => [ 'id.prepend("vendor/")', %i[dynamic_dispatch endpoint] ],
    "replace" => [ 'id.replace("vendor/flowsheets")', %i[endpoint] ],
    "clear" => [ "id.clear", %i[endpoint] ],
    "a_bang_method" => [ 'id.gsub!("a", "b")', %i[endpoint] ]
  }.freeze

  MUTATING_CALLS.each do |name, (mutation, kinds)|
    define_method("test_r4_required_parameter_mutated_by_#{name}_as_id") do
      inject("def vm(id)\n  #{mutation}\n  fhir_read(\"Patient\", id)\nend\n")
      assert_findings check, { "vm" => kinds }
    end
  end

  def test_r4_required_keyword_parameter_mutated_as_id
    inject("def vm(id:)\n  id << \"/_vendor\"\n  fhir_read(\"Patient\", id)\nend\n")
    assert_findings check, { "vm" => %i[endpoint] }
  end

  # (A) forwarders are computed across all generic files: find_patient forwards to fhir_read in
  # fhir_adapter.rb, and this call site is in base.rb.
  def test_r4_forwarder_called_from_another_generic_file
    inject_base("def vb(pid)\n  find_patient(\"\#{pid}/_vendor/flowsheets\")\nend\n")
    assert_findings check, { "vb" => %i[endpoint] }, file: BASE
  end

  # (C) HTTP verbs and open as block-pass symbols.
  %w[get read open].each do |verb|
    define_method("test_r4_block_pass_of_#{verb}_is_only_transport") do
      inject("def vx(list)\n  list.map(&:#{verb})\nend\n")
      assert_only_finding check, "vx", :transport
    end
  end

  # The gate scenario as given. `:get` here is a plain symbol argument, which no rule names, so
  # the contract's exact set is dynamic_dispatch alone; a transport finding beside it is tolerated.
  def test_r4_try_with_a_verb_symbol_is_dynamic_dispatch
    inject("def vx(client)\n  client.try(:get, \"/x\")\nend\n")
    result = check
    refute result.ok?, "try must fail"
    assert_empty result.errors
    assert_equal [ "#{ADAPTER}#vx" ], result.findings.map(&:location).uniq
    assert_includes kinds_at(result, "vx"), :dynamic_dispatch
    assert_empty kinds_at(result, "vx") - %i[dynamic_dispatch transport]
  end

  VISIBILITY_CALLS = %w[public private protected module_function private_class_method public_class_method].freeze

  VISIBILITY_CALLS.each do |name|
    define_method("test_r4_#{name}_with_a_string_is_only_dynamic_dispatch") do
      inject(%(#{name} "to_s"\n))
      assert_findings check, { "(top)" => %i[dynamic_dispatch] }
    end
  end

  # (D)/(E) only FhirAdapter#initialize may write a listed ivar, not any def named initialize.
  # A @base_url write may report :endpoint beside :state (round 3).
  def test_r4_base_initialize_writing_base_url_is_state
    inject_base("def initialize(base_url)\n  @base_url = base_url\nend\n")
    result = check
    refute result.ok?, "Base#initialize is not the adapter's initialize"
    assert_empty result.errors
    assert_equal [ "#{BASE}#initialize" ], result.findings.map(&:location).uniq
    kinds = result.findings.map(&:kind).uniq
    assert_includes kinds, :state
    assert_empty kinds - %i[state endpoint]
  end

  # (E) `def obj.x` is not an instance def of the adapter: a singleton `initialize` on a local is
  # not FhirAdapter#initialize, so its ivar write is :state. Section B names singleton defs "on a
  # constant" as :plumbing; whether a def on a local is one too is not specified, so :plumbing
  # beside :state is tolerated. :state itself is required.
  def test_r4_singleton_def_on_a_local_is_not_the_adapters_initialize
    inject("def vendor_o(obj)\n  def obj.initialize\n    @proxy_uri = 1\n  end\nend\n")
    result = check
    refute result.ok?, "a singleton def on a local must not count as the adapter's initialize"
    assert_empty result.errors
    assert_equal [ "#{ADAPTER}#initialize" ], result.findings.map(&:location).uniq
    assert_includes kinds_at(result, "initialize"), :state
    assert_empty kinds_at(result, "initialize") - %i[state plumbing]
  end

  # --- round 4 (E): generated, one name per test ---------------------------------------------

  SINK_CALLS = {
    "http_get" => "http_get(url)", "http_post" => 'http_post(url, "{}")', "http_put" => 'http_put(url, "{}")',
    "execute_http" => "execute_http(:get, url)", "collect_search_pages" => "collect_search_pages(url)",
    "fetch_bundle_page" => "fetch_bundle_page(url)", "build_http" => "build_http(url)"
  }.freeze

  def test_r4_sink_calls_cover_every_request_sink
    assert_equal FhirBoundary::REQUEST_SINKS.map(&:to_s).sort, SINK_CALLS.keys.sort
  end

  SINK_CALLS.each do |sink, call|
    define_method("test_r4_#{sink}_called_from_a_new_def_is_only_request_sink") do
      inject("def vendor_sink(url)\n  #{call}\nend\n")
      assert_only_finding check, "vendor_sink", :request_sink
    end
  end

  # Every dynamic call the contract names through round 4, apart from the ones the round-3
  # generator above already covers. instance_variable_set also reports :endpoint (round 2).
  ROUND_FOUR_DYNAMIC_CALLS = %w[
    send public_send __send__ eval instance_eval class_eval module_eval instance_exec define_method
    const_get const_set const_source_location constantize safe_constantize method instance_variable_set
    binding local_variable_set local_variable_get
    try try! refine using delegate def_delegator def_delegators instance_delegate
  ].freeze

  def test_r4_dynamic_call_tests_cover_every_dynamic_call
    assert_empty FhirBoundary::DYNAMIC_CALLS.map(&:to_s) - ROUND_FOUR_DYNAMIC_CALLS - ROUND_TWO_DYNAMIC_CALLS
    %w[try try! refine using delegate def_delegator def_delegators instance_delegate].each do |name|
      assert_includes FhirBoundary::DYNAMIC_CALLS, name.to_sym
    end
  end

  ROUND_FOUR_DYNAMIC_CALLS.each do |name|
    define_method("test_r4_#{name.sub('!', '_bang')}_call_is_only_dynamic_dispatch") do
      inject("def vendor_d(target)\n  target.#{name}(:to_s)\nend\n")
      kinds = name == "instance_variable_set" ? %i[dynamic_dispatch endpoint] : %i[dynamic_dispatch]
      assert_findings check, { "vendor_d" => kinds }
    end
  end

  VENDOR_TRANSPORT_CONSTANTS = %w[Faraday HTTParty RestClient Excon Typhoeus HTTPX HTTP HTTPClient Socket
                                  TCPSocket UDPSocket OpenURI Curl].freeze

  def test_r4_transport_constants_constant
    assert_equal VENDOR_TRANSPORT_CONSTANTS.sort, FhirBoundary::TRANSPORT_CONSTANTS.sort
  end

  VENDOR_TRANSPORT_CONSTANTS.each do |name|
    define_method("test_r4_reference_to_#{name}_is_constant_and_transport") do
      inject("def vendor_t\n  #{name}\nend\n")
      assert_findings check, { "vendor_t" => %i[constant transport] }
    end
  end

  # A sink URL built on @base_url: each clause of the static-text check alone, and the boundary
  # after a literal resource type. The first three are safe, so only the sink call is reported.
  SINK_URLS = {
    "literal_type_and_id" => [ '/Patient/#{id}', %i[request_sink] ],
    "literal_type_alone" => [ "/Patient", %i[request_sink] ],
    "literal_type_and_query" => [ '/Patient?name=#{id}', %i[request_sink] ],
    "dot_dot_segment" => [ '/Patient/../#{id}', %i[endpoint request_sink] ],
    "single_dot_segment" => [ '/Patient/./#{id}', %i[endpoint request_sink] ],
    "percent_encoded_dot" => [ '/Patient/%2e%2e/#{id}', %i[endpoint request_sink] ],
    "upper_case_percent_encoded_dot" => [ '/Patient/%2E%2E/#{id}', %i[endpoint request_sink] ],
    "double_slash" => [ '/Patient//#{id}', %i[endpoint request_sink] ],
    "backslash" => [ '/Patient/x\\\\y/#{id}', %i[endpoint request_sink] ],
    "semicolon" => [ '/Patient/x;y/#{id}', %i[endpoint request_sink] ],
    "literal_type_run_into_an_embedded_part" => [ '/Patient#{id}', %i[endpoint request_sink] ],
    "literal_type_with_a_suffix" => [ '/PatientX/#{id}', %i[endpoint request_sink] ]
  }.freeze

  SINK_URLS.each do |name, (path, kinds)|
    define_method("test_r4_sink_url_with_#{name}") do
      inject("def vu(id)\n  http_get(\"\#{@base_url}#{path}\")\nend\n")
      assert_findings check, { "vu" => kinds }
    end
  end

  # --- round 4 (E): the remaining unpinned rules ---------------------------------------------

  # Both recorded ID_LOCALS conditions: assigned exactly once, from the recorded receiverless call.
  ID_LOCAL = "id = medication_id_from_reference(reference)"

  def test_r4_recorded_id_local_assigned_twice_is_endpoint
    substitute(ADAPTER, ID_LOCAL, "#{ID_LOCAL}\n        id = reference if id.nil?")
    assert_findings check, { "bundled_medication" => %i[endpoint] }
  end

  def test_r4_recorded_id_local_assigned_twice_from_the_recorded_call_is_endpoint
    substitute(ADAPTER, ID_LOCAL, "#{ID_LOCAL}\n        #{ID_LOCAL}")
    assert_findings check, { "bundled_medication" => %i[endpoint] }
  end

  def test_r4_recorded_id_local_assigned_from_another_call_is_endpoint
    substitute(ADAPTER, ID_LOCAL, "id = medication_reference_string(reference)")
    assert_findings check, { "bundled_medication" => %i[endpoint] }
  end

  def test_r4_recorded_id_local_assigned_from_the_recorded_name_on_a_receiver_is_endpoint
    substitute(ADAPTER, ID_LOCAL, "id = reference.medication_id_from_reference(reference)")
    assert_findings check, { "bundled_medication" => %i[endpoint] }
  end

  # The adapter's own wrapper may pass its resource_type parameter on only if it never assigns it.
  def test_r4_wrapper_reassigning_its_resource_type_parameter_is_resource_type
    call = "resources = list_search_resources(resource_type, params)"
    substitute(ADAPTER, call, "resource_type = \"Patient\"\n        #{call}")
    assert_findings check, { "references_from_search" => %i[resource_type] }
  end

  # The Net::HTTP constant is allowed inside build_http; a call on it other than Proxy is not.
  def test_r4_net_http_call_inside_build_http_is_transport
    substitute(ADAPTER, "klass.new(uri.host, uri.port)", "Net::HTTP.new(uri.host, uri.port)")
    assert_findings check, { "build_http" => %i[plumbing transport] }
  end

  def test_r4_files_without_the_adapter_are_an_error
    result = check(files: FhirBoundary::GENERIC_PATH - [ ADAPTER ])
    refute result.ok?, "a file list without the adapter checks no plumbing"
    assert(result.errors.any? { |error| error.include?(ADAPTER) }, result.message)
    assert_empty result.findings
  end

  # Without the blank-location rule the entry would only be reported as stale, so the error must
  # name the location key.
  def test_r4_blank_registry_location_is_an_error
    write_registry("exceptions:\n  - location: \"  \"\n    kind: endpoint\n" \
                   "    justification: \"Synthetic entry with a blank location\"\n    sunset: 2027-06-30\n")
    result = check
    assert_registry_error result
    assert(result.errors.any? { |error| error.match?(/location/i) }, result.message)
  end

  # The byte sits in a comment, where the parser does not look: only the encoding check sees it.
  def test_r4_invalid_byte_in_a_comment_is_an_error_naming_the_file
    path = File.join(@root, ADAPTER)
    File.binwrite(path, File.binread(path) + "\n# synthetic note ".b + "\xff".b + "\n".b)
    result = check
    refute result.ok?, "a source with an invalid byte sequence must not pass"
    assert(result.errors.any? { |error| error.include?(ADAPTER) }, result.message)
    assert_empty result.findings
  end

  # --- round 4: what stays clean -------------------------------------------------------------

  ROUND_FOUR_CLEAN = {
    "required_keyword_parameter_as_id" => <<~BODY,
      def ok_kw(id:)
        fhir_read("Patient", id)
      end
    BODY
    "interpolated_required_parameter_as_id" => <<~'BODY',
      def read_patient_raw(id)
        fhir_read("Patient", "#{id}")
      end
    BODY
    "required_parameter_bound_to_a_forwarded_keyword" => <<~BODY,
      def read_patient_document(patient_identifier:)
        fhir_read("Patient", patient_identifier)
      end

      def ok_document(pid)
        read_patient_document(patient_identifier: pid)
      end
    BODY
    "interpolated_required_parameter_at_a_forwarder_call_site" => <<~'BODY',
      def ok_patient(pid)
        find_patient("#{pid}")
      end
    BODY
    "standard_operation_suffix_at_a_forwarder_call_site" => <<~'BODY',
      def ok_everything(pid)
        find_patient("#{pid}/$everything")
      end
    BODY
    "non_mutating_call_on_an_id_parameter" => <<~BODY,
      def ok_checked(id)
        return nil if id.empty?

        fhir_read("Patient", id)
      end
    BODY
    "visibility_with_a_symbol" => <<~BODY,
      def ok_hidden
        nil
      end
      private :ok_hidden
    BODY
    "singleton_def_on_self" => <<~BODY
      def self.ok_label
        "stock"
      end
    BODY
  }.freeze

  ROUND_FOUR_CLEAN.each do |name, body|
    define_method("test_r4_#{name}_is_clean") do
      inject(body)
      assert_clean check
    end
  end

  # --- round 5: the adapter contract split into ports (#1072) -----------------------------------
  #
  # The contract moved out of base.rb into five port modules and UnsupportedOperation. They are
  # generic path: a vendor call added to a port default is as much vendor surface as one in the
  # adapter. Base mixes the ports in, and Base and UnsupportedOperation each own a little state.

  PORT_EHR = "lib/corvid/adapters/ports/ehr.rb"
  PORT_VAULT = "lib/corvid/adapters/ports/vault.rb"
  UNSUPPORTED = "lib/corvid/adapters/unsupported_operation.rb"

  # Appends to a file that must be part of the scanned generic path (setup copies exactly that).
  def append_scanned(rel, text)
    assert_includes FhirBoundary::GENERIC_PATH, rel, "#{rel} must be scanned as generic path"
    append(rel, text)
  end

  def prepend_scanned(rel, text)
    assert_includes FhirBoundary::GENERIC_PATH, rel, "#{rel} must be scanned as generic path"
    path = File.join(@root, rel)
    File.write(path, text + File.read(path))
  end

  # (3) port files are scanned.
  def test_r5_vendor_constant_in_a_port_default_is_constant
    append_scanned(PORT_EHR, <<~RUBY)

      module Corvid
        module Adapters
          module Ports
            module Ehr
              def vendor_lookup(id)
                VendorSdk::Client.lookup(id)
              end
            end
          end
        end
      end
    RUBY
    assert_findings check, { "vendor_lookup" => %i[constant] }, file: PORT_EHR
  end

  def test_r5_vendor_require_appended_to_a_port_file_is_require
    append_scanned(PORT_VAULT, "\nrequire \"vendor_sdk\"\n")
    assert_findings check, { "(top)" => %i[require] }, file: PORT_VAULT
  end

  def test_r5_vendor_require_prepended_to_a_port_file_is_require
    prepend_scanned(PORT_VAULT, "require \"vendor_sdk\"\n")
    assert_findings check, { "(top)" => %i[require] }, file: PORT_VAULT
  end

  # (4) mixins: only a constant that resolves to a module of the generic path may be mixed in.
  # The clean case is the real base.rb, which includes the five ports (test_real_tree_is_clean).
  def test_r5_include_of_a_vendor_module_in_base_is_dynamic_dispatch_and_constant
    inject_base("include VendorSdk::Mixin\n")
    assert_findings check, { "(top)" => %i[constant dynamic_dispatch] }, file: BASE
  end

  def test_r5_include_of_a_non_constant_in_base_is_dynamic_dispatch
    inject_base("include(vendor_mixin)\n")
    assert_findings check, { "(top)" => %i[dynamic_dispatch] }, file: BASE
  end

  # (5) ivars owned by other generic-path classes: @claimed_ports is written only by
  # Base.claims_ports, @port and @operation only by UnsupportedOperation#initialize. Reading them,
  # and UnsupportedOperation's attr_reader, is the clean real tree.
  def test_r5_adapter_def_writing_claimed_ports_is_state
    inject("def vendor_claim\n  @claimed_ports = []\nend\n")
    assert_only_finding check, "vendor_claim", :state
  end

  def test_r5_base_class_def_other_than_claims_ports_writing_claimed_ports_is_state
    inject_base("def self.vendor_claims\n  @claimed_ports = [ :ehr ]\nend\n")
    assert_findings check, { "vendor_claims" => %i[state] }, file: BASE
  end

  def test_r5_unsupported_operation_def_other_than_initialize_writing_port_is_state
    append_scanned(UNSUPPORTED, <<~RUBY)

      module Corvid
        module Adapters
          class UnsupportedOperation
            def vendor_port(port)
              @port = port
            end
          end
        end
      end
    RUBY
    assert_findings check, { "vendor_port" => %i[state] }, file: UNSUPPORTED
  end

  # --- review (#1070): statement boundaries and DELETE -----------------------------------------

  DOT_SEGMENT_RETURN = "return true if forbidden_next_path?(raw) || forbidden_next_path?(decoded)"

  # A meaningful newline is a statement boundary: splitting after `return` makes the def return nil
  # unconditionally, so the fingerprint must change although only a line break was added.
  def test_r6_newline_after_return_in_dot_segment_path_is_plumbing
    substitute(ADAPTER, DOT_SEGMENT_RETURN,
               "return\n        true if forbidden_next_path?(raw) || forbidden_next_path?(decoded)")
    assert_findings check, { "dot_segment_path?" => %i[plumbing] }
  end

  def test_r6_fingerprint_changes_when_a_statement_is_split
    before = FhirBoundary.fingerprints(root: @root)
    substitute(ADAPTER, DOT_SEGMENT_RETURN,
               "return\n        true if forbidden_next_path?(raw) || forbidden_next_path?(decoded)")
    after = FhirBoundary.fingerprints(root: @root)
    assert_equal [ "dot_segment_path?" ], (before.keys | after.keys).reject { |name| before[name] == after[name] }
  end

  # A line break inside an expression (an ignored newline) is still formatting only.
  def test_r6_line_break_inside_an_expression_is_not_a_finding
    substitute(ADAPTER, DOT_SEGMENT_RETURN,
               "return true if forbidden_next_path?(raw) ||\n          forbidden_next_path?(decoded)")
    assert_clean check
  end

  def test_r6_blank_lines_between_statements_are_not_a_finding
    substitute(ADAPTER, DOT_SEGMENT_RETURN, "\n\n        #{DOT_SEGMENT_RETURN}\n\n")
    assert_clean check
  end

  DELETE_CALLS = {
    "delete_on_a_client" => "client.delete(\"/api/vendor/flowsheets\")",
    "request_delete_on_a_client" => "client.request_delete(\"/api/vendor/flowsheets\")",
    "receiverless_delete" => "delete(\"/api/vendor/flowsheets\")",
    "block_pass_delete" => "[ client ].map(&:delete)",
    "block_pass_request_delete" => "[ client ].map(&:request_delete)",
    "delete_as_a_write_target" => "client.delete ||= 1",
    "string_delete_outside_the_pinned_call" => "client.to_s.delete(\"/\")"
  }.freeze

  DELETE_CALLS.each do |name, call|
    define_method("test_r6_#{name}_is_transport") do
      inject("def vendor_delete(client)\n  #{call}\nend\n")
      assert_findings check, { "vendor_delete" => %i[transport] }
    end
  end

  def test_r6_http_verbs_include_delete_and_request_delete
    assert_includes FhirBoundary::HTTP_VERBS, :delete
    assert_includes FhirBoundary::HTTP_VERBS, :request_delete
  end

  # The one String#delete the real tree makes stays clean in require_path_qualified_base_url!, but
  # the same shape in another adapter def is a request.
  def test_r6_pinned_string_delete_shape_elsewhere_is_transport
    inject("def vendor_delete(uri)\n  uri.path.to_s.delete(\"/\").empty?\nend\n")
    assert_findings check, { "vendor_delete" => %i[transport] }
  end

  def test_r6_net_http_delete_in_execute_http_is_transport
    substitute(ADAPTER, "Net::HTTP::Put", "Net::HTTP::Delete")
    assert_finding_kind check, :transport
  end

  # --- review (#1070) round 2: what a fingerprint counts -------------------------------------

  # A line break before a closer, or a ternary `:`, is formatting: Prism lexes it as NEWLINE, but
  # it separates no statements.
  FORMATTING_ONLY = {
    "closing_paren_on_its_own_line" => [ "forbidden_next_path?(decoded)",
                                         "forbidden_next_path?(\n          decoded\n        )" ],
    "closing_brace_on_its_own_line" => [ 'segment == ".." }', "segment == \"..\"\n        }" ],
    "def_parameters_on_their_own_lines" => [ "def dot_segment_path?(href)",
                                             "def dot_segment_path?(\n        href\n      )" ],
    "end_joined_onto_the_last_line" => [ "false\n      end\n\n      def forbidden_next_path?",
                                         "false end\n\n      def forbidden_next_path?" ],
    "semicolon_for_a_newline" => [ "raw = URI.parse(href).path.to_s\n        decoded",
                                   "raw = URI.parse(href).path.to_s; decoded" ],
    "semicolon_before_a_newline" => [ "raw = URI.parse(href).path.to_s\n        decoded",
                                      "raw = URI.parse(href).path.to_s;\n        decoded" ]
  }.freeze

  FORMATTING_ONLY.each do |name, (from, to)|
    define_method("test_r7_#{name}_is_not_a_finding") do
      substitute(ADAPTER, from, to)
      assert_clean check
    end
  end

  # A space before an argument list changes what the parentheses bind (`f (a) || b` is
  # `f((a) || b)`); the lexer marks it with a different token type, and the fingerprint must count it.
  MEANING_BY_SPACE = {
    "space_before_call_parens_in_dot_segment_path" => [ "forbidden_next_path?(raw) ||",
                                                        "forbidden_next_path? (raw) ||", "dot_segment_path?" ],
    "space_before_call_parens_in_fhir_id" => [ "id.is_a?(String) && FHIR_ID.match?(id)",
                                               "id.is_a? (String) && FHIR_ID.match?(id)", "fhir_id?" ]
  }.freeze

  MEANING_BY_SPACE.each do |name, (from, to, method)|
    define_method("test_r7_#{name}_is_plumbing") do
      substitute(ADAPTER, from, to)
      assert_findings check, { method => %i[plumbing] }
    end
  end
end
