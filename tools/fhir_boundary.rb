# frozen_string_literal: true

require "prism"
require "yaml"
require "date"

# Static check for the stock-FHIR boundary (#551, first slice).
#
# The generic adapter path (GENERIC_PATH) may reach only the certified-API surface: FHIR R4
# resources, standard operations, and the adapter's own HTTP plumbing. Anything else is a
# finding, and a finding fails the check unless the exception registry
# (config/fhir_boundary_exceptions.yml) declares it with a justification and a sunset date.
#
# The check fails closed: a file it cannot read or parse, a registry it cannot load, an expired
# or stale entry, and a resource type it cannot determine are all failures, never skips.
# Errors are never exemptible. The per-source conformance matrix is a later slice.
module FhirBoundary
  GENERIC_PATH = %w[
    lib/corvid/adapters/base.rb
    lib/corvid/adapters/fhir_adapter.rb
    lib/corvid/fhir_reference.rb
    lib/corvid/value_objects.rb
    lib/corvid/adapter_error.rb
  ].freeze

  REGISTRY_PATH = "config/fhir_boundary_exceptions.yml"

  # FHIR R4 (4.0.1) resource types.
  R4_RESOURCE_TYPES = %w[
    Account ActivityDefinition AdverseEvent AllergyIntolerance Appointment AppointmentResponse
    AuditEvent Basic Binary BiologicallyDerivedProduct BodyStructure Bundle CapabilityStatement
    CarePlan CareTeam CatalogEntry ChargeItem ChargeItemDefinition Claim ClaimResponse
    ClinicalImpression CodeSystem Communication CommunicationRequest CompartmentDefinition
    Composition ConceptMap Condition Consent Contract Coverage CoverageEligibilityRequest
    CoverageEligibilityResponse DetectedIssue Device DeviceDefinition DeviceMetric DeviceRequest
    DeviceUseStatement DiagnosticReport DocumentManifest DocumentReference
    EffectEvidenceSynthesis Encounter Endpoint EnrollmentRequest EnrollmentResponse EpisodeOfCare
    EventDefinition Evidence EvidenceVariable ExampleScenario ExplanationOfBenefit
    FamilyMemberHistory Flag Goal GraphDefinition Group GuidanceResponse HealthcareService
    ImagingStudy Immunization ImmunizationEvaluation ImmunizationRecommendation
    ImplementationGuide InsurancePlan Invoice Library Linkage List Location Measure MeasureReport
    Media Medication MedicationAdministration MedicationDispense MedicationKnowledge
    MedicationRequest MedicationStatement MedicinalProduct MedicinalProductAuthorization
    MedicinalProductContraindication MedicinalProductIndication MedicinalProductIngredient
    MedicinalProductInteraction MedicinalProductManufactured MedicinalProductPackaged
    MedicinalProductPharmaceutical MedicinalProductUndesirableEffect MessageDefinition
    MessageHeader MolecularSequence NamingSystem NutritionOrder Observation
    ObservationDefinition OperationDefinition OperationOutcome Organization
    OrganizationAffiliation Parameters Patient PaymentNotice PaymentReconciliation Person
    PlanDefinition Practitioner PractitionerRole Procedure Provenance Questionnaire
    QuestionnaireResponse RelatedPerson RequestGroup ResearchDefinition ResearchElementDefinition
    ResearchStudy ResearchSubject RiskAssessment RiskEvidenceSynthesis Schedule SearchParameter
    ServiceRequest Slot Specimen SpecimenDefinition StructureDefinition StructureMap Subscription
    Substance SubstanceNucleicAcid SubstancePolymer SubstanceProtein
    SubstanceReferenceInformation SubstanceSourceMaterial SubstanceSpecification SupplyDelivery
    SupplyRequest Task TerminologyCapabilities TestReport TestScript ValueSet VerificationResult
    VisionPrescription
  ].freeze

  # FHIR operations the generic path may name (without the "$").
  STANDARD_OPERATIONS = %w[export everything validate meta expand lookup validate-code translate match].freeze


  FINDING_KINDS = %i[resource_type operation transport request_sink endpoint require dynamic_dispatch
                     constant].freeze

  ADAPTER_FILE = "lib/corvid/adapters/fhir_adapter.rb"
  ADAPTER_CLASS = "Corvid::Adapters::FhirAdapter"

  # Every constant the real generic path references from outside itself (recorded allowlist).
  # A constant defined inside the generic path files is allowed without being listed.
  EXTERNAL_CONSTANTS = %w[
    ArgumentError Array Data Date Encoding Encoding::UTF_8 EncodingError Float Hash IOError IPAddr
    IPAddr::Error Integer JSON JSON::ParserError Net::HTTP Net::HTTP::Get Net::HTTP::Post Net::HTTP::Put
    Net::HTTPBadResponse Net::HTTPCreated Net::HTTPHeaderSyntaxError Net::HTTPSuccess Net::ProtocolError
    NotImplementedError Numeric OpenSSL::SSL::SSLError OpenSSL::SSL::VERIFY_PEER Regexp SocketError
    StandardError String Symbol SystemCallError Time Timeout::Error TypeError URI URI::Error
    URI::InvalidURIError ZeroDivisionError Zlib::Error
  ].freeze

  FHIR_WRAPPERS = %i[fhir_read fhir_search fhir_create fhir_update references_from_search
                     list_search_resources clinical_search validated_search].freeze
  ID_WRAPPERS = %i[fhir_read fhir_update].freeze
  TRANSPORT_CONSTANTS = %w[Faraday HTTParty RestClient Excon Typhoeus HTTPX HTTP HTTPClient Socket
                           TCPSocket UDPSocket OpenURI Curl].freeze
  NET_REQUEST_CLASSES = %w[Get Post Put].freeze
  PROCESS_CALLS = %i[system exec spawn fork syscall].freeze
  REQUEST_SINKS = %i[http_get http_post http_put execute_http collect_search_pages fetch_bundle_page
                     build_http].freeze
  # Which sink each plumbing def of the adapter may call. Nothing else may call a sink.
  SINK_CALLERS = {
    "fhir_read" => %i[http_get], "fhir_search" => %i[collect_search_pages],
    "collect_search_pages" => %i[fetch_bundle_page], "fetch_bundle_page" => %i[http_get],
    "fhir_create" => %i[http_post], "fhir_update" => %i[http_put],
    "http_get" => %i[execute_http], "http_post" => %i[execute_http], "http_put" => %i[execute_http],
    "execute_http" => %i[build_http]
  }.freeze
  PLUMBING_DEFS = (SINK_CALLERS.keys + %w[build_http]).freeze
  SENSITIVE_SYMBOLS = (REQUEST_SINKS + FHIR_WRAPPERS).map(&:to_s).freeze
  REQUIRE_ALLOWLIST = %w[net/http json uri ipaddr date time bigdecimal openssl zlib corvid/adapters/base
                         corvid/value_objects corvid/fhir_reference corvid/adapter_error].freeze
  DYNAMIC_CALLS = %i[send public_send __send__ eval instance_eval class_eval module_eval instance_exec
                     define_method const_get method alias_method instance_method public_instance_method
                     public_method singleton_method bind bind_call to_proc instance_variable_set
                     instance_variable_get define_singleton_method class_exec module_exec remove_method
                     undef_method method_missing respond_to_missing?].freeze

  OPERATION_MARK = /\$|%24/
  ID_SUFFIX = %r{\A/\$[A-Za-z0-9_-]+\z}
  R4_PATH = %r{\A/(?:#{R4_RESOURCE_TYPES.join('|')})(?:([/?])|\z)}
  ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/
  ENTRY_KEYS = %w[location kind justification sunset].freeze
  REGISTRY_KEYS = %w[exceptions].freeze

  Finding = Struct.new(:file, :line, :method, :kind, :detail) do
    def location
      "#{file}##{method}"
    end
  end

  Result = Struct.new(:findings, :errors, :message) do
    def ok?
      findings.empty? && errors.empty?
    end
  end

  # Constant paths: `A::B` is read as segments, and a path with a non-constant part is dynamic.
  module ConstPaths
    module_function

    # The segment a path node adds. Prism before 1.0 exposes it as `child`, later as `name`.
    def path_segment(node)
      (node.respond_to?(:name) ? node.name : node.child&.name)&.to_s
    end

    # [segments, rooted] for a constant read or path; nil when some part is not a constant.
    def const_path(node)
      case node
      when Prism::ConstantReadNode then [ [ node.name.to_s ], false ]
      when Prism::ConstantPathNode then path_of(node)
      end
    end

    def path_of(node)
      segment = path_segment(node)
      return nil unless segment
      return [ [ segment ], true ] if node.parent.nil?

      parent = const_path(node.parent)
      parent && [ parent.first + [ segment ], parent.last ]
    end

    # Every constant name a node mentions, whether or not the path is dynamic.
    def segments(node)
      case node
      when Prism::ConstantReadNode then [ node.name.to_s ]
      when Prism::ConstantPathNode, Prism::ConstantPathTargetNode
        segments(node.parent) + [ path_segment(node) ].compact
      else []
      end
    end
  end

  # Names of modules, classes and constants the generic path files define themselves.
  class DefinedNames < Prism::Visitor
    include ConstPaths

    attr_reader :names

    def initialize(names)
      super()
      @names = names
    end

    def visit_class_node(node)
      @names.merge(segments(node.constant_path))
      super
    end

    def visit_module_node(node)
      @names.merge(segments(node.constant_path))
      super
    end

    %i[constant_write constant_or_write constant_and_write constant_operator_write
       constant_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        @names << node.name.to_s
        super(node)
      end
    end

    %i[constant_path_write constant_path_or_write constant_path_and_write
       constant_path_operator_write].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        @names.merge(segments(node.target))
        super(node)
      end
    end

    def visit_constant_path_target_node(node)
      @names.merge(segments(node))
      super
    end
  end

  def self.check(root:, files:, registry:, today:)
    errors = input_errors(files, today)
    return failure(errors, registry) if errors.any?

    parsed = files.to_h { |file| [ file, parse_file(root, file, errors) ] }.compact
    findings = scan_all(parsed, errors)
    entries = load_registry(root, registry, today, errors)
    remaining = apply_registry(entries, findings, errors, stale_check: errors.none? { |e| e.start_with?("source ") })
    Result.new(remaining, errors, build_message(remaining, errors, registry))
  rescue StandardError, SystemStackError => e
    failure([ "FHIR boundary check could not run (#{e.class})" ], registry)
  end

  def self.failure(errors, registry)
    Result.new([], errors, build_message([], errors, registry.to_s))
  end

  def self.input_errors(files, today)
    errors = []
    unless files.is_a?(Array) && !files.empty? && files.all?(String)
      errors << "files must be a non-empty Array of repo-relative path Strings"
    end
    errors << "today must be a Date" unless today.is_a?(Date)
    errors
  end

  # The parsed tree, or nil with an error naming the file (a file is never skipped silently).
  def self.parse_file(root, file, errors)
    source = File.binread(File.join(root, file)).force_encoding(Encoding::UTF_8)
    return source_error(errors, file, "is not valid UTF-8") unless source.valid_encoding?

    parsed = Prism.parse(source)
    return parsed if parsed.errors.none?

    first = parsed.errors.first
    source_error(errors, file, "does not parse (line #{first.location.start_line}: #{first.message})")
  rescue SystemCallError, IOError => e
    source_error(errors, file, "is missing or unreadable (#{e.class})")
  rescue StandardError => e
    source_error(errors, file, "could not be read (#{e.class})")
  end

  def self.source_error(errors, file, text)
    errors << "source #{file} #{text}"
    nil
  end

  def self.scan_all(parsed, errors)
    defined = Set.new
    parsed.each_value { |result| DefinedNames.new(defined).visit(result.value) }
    parsed.flat_map do |file, result|
      Scanner.new(file, defined).tap { |scanner| scanner.visit(result.value) }.findings
    rescue StandardError, SystemStackError => e
      errors << "source #{file} could not be scanned (#{e.class})"
      []
    end
  rescue StandardError, SystemStackError => e
    errors << "source files could not be scanned (#{e.class})"
    []
  end

  # Returns the valid, unexpired entries as [location, kind] pairs; appends every problem to errors.
  def self.load_registry(root, registry, today, errors)
    text = File.read(File.join(root, registry))
    duplicate_keys(Psych.parse(text)).each { |key| errors << "registry #{registry}: duplicate key `#{key}`" }
    data = YAML.safe_load(text, permitted_classes: [ Date ])
    return registry_entries(data, registry, today, errors) if registry_shape?(data, registry, errors)

    []
  rescue StandardError, SyntaxError => e
    errors << "registry #{registry} cannot be loaded (#{e.class}: #{e.message.lines.first&.strip})"
    []
  end

  def self.registry_shape?(data, registry, errors)
    unless data.is_a?(Hash) && data["exceptions"].is_a?(Array)
      errors << "registry #{registry}: top level must be a Hash whose `exceptions` key is an Array"
      return false
    end
    (data.keys - REGISTRY_KEYS).each { |key| errors << "registry #{registry}: unknown top-level key #{key.inspect}" }
    true
  end

  def self.registry_entries(data, registry, today, errors)
    pairs = data["exceptions"].each_with_index.filter_map { |entry, index| validate_entry(entry, index, today, errors) }
    pairs.select { |pair| pairs.count(pair) > 1 }.uniq.each do |location, kind|
      errors << "registry #{registry}: duplicate entry for #{location} (#{kind})"
    end
    pairs
  end

  # Keys that appear twice in one YAML mapping, anywhere in the document (safe_load keeps the last).
  def self.duplicate_keys(node, found = [])
    return found unless node

    if node.is_a?(Psych::Nodes::Mapping)
      keys = node.children.each_slice(2).filter_map { |key, _| key.value if key.respond_to?(:value) }
      found.concat(keys.select { |key| keys.count(key) > 1 }.uniq)
    end
    (node.children || []).each { |child| duplicate_keys(child, found) }
    found
  end

  def self.validate_entry(entry, index, today, errors)
    label = "registry entry ##{index + 1}"
    problems = entry_problems(entry, today)
    problems.each { |problem| errors << "#{label}: #{problem}" }
    problems.empty? ? [ entry["location"], entry["kind"].to_sym ] : nil
  end

  def self.entry_problems(entry, today)
    return [ "must be a Hash" ] unless entry.is_a?(Hash)

    keys = entry.keys.map(&:to_s)
    problems = (ENTRY_KEYS - keys).map { |key| "missing key `#{key}`" }
    problems += (keys - ENTRY_KEYS).map { |key| "unknown key `#{key}`" }
    return problems if problems.any?

    problems << "blank location" unless present_string?(entry["location"])
    problems << "unknown kind #{entry['kind'].inspect}" unless FINDING_KINDS.map(&:to_s).include?(entry["kind"])
    problems << "blank justification" unless present_string?(entry["justification"])
    problems.concat(sunset_problems(entry["sunset"], today))
  end

  # The exception expires ON the sunset date: a sunset on or before today fails.
  def self.sunset_problems(value, today)
    sunset = parse_sunset(value)
    return [ "sunset #{value.inspect} is not an ISO date (YYYY-MM-DD)" ] unless sunset

    sunset <= today ? [ "sunset #{sunset} has expired (on or before #{today})" ] : []
  end

  def self.parse_sunset(value)
    return value if value.is_a?(Date)
    return nil unless value.is_a?(String) && value.match?(ISO_DATE)

    Date.iso8601(value)
  rescue Date::Error
    nil
  end

  def self.present_string?(value)
    value.is_a?(String) && !value.strip.empty?
  end

  # Drops exempted findings; a valid entry matching no finding is a stale-entry error.
  def self.apply_registry(entries, findings, errors, stale_check:)
    declared = entries.uniq
    if stale_check
      (declared - findings.map { |f| [ f.location, f.kind ] }).each do |location, kind|
        errors << "registry entry #{location} (#{kind}) matches no finding; remove the stale entry"
      end
    end
    findings.reject { |f| declared.include?([ f.location, f.kind ]) }
  end

  def self.build_message(findings, errors, registry)
    return "FHIR boundary: ok" if findings.empty? && errors.empty?

    lines = [ "FHIR boundary check failed." ]
    findings.each { |f| lines << "  #{f.file}:#{f.line} #{f.kind} in #{f.method}: #{f.detail}" }
    errors.each { |error| lines << "  error: #{error}" }
    lines << "Vendor-specific code in the generic path must be declared in #{registry} " \
             "(location, kind, justification, sunset); errors cannot be declared."
    lines.join("\n")
  end

  Owner = Struct.new(:name, :singleton)
  DefInfo = Struct.new(:name, :qualified, :params, :assigned)

  # Local variables a def binds: its parameters, and every in-def assignment (value nil = unknown).
  class LocalBindings < Prism::Visitor
    attr_reader :assigned

    def initialize
      super()
      @assigned = Hash.new { |hash, name| hash[name] = [] }
    end

    def visit_def_node(_node); end # a nested def has its own locals

    def visit_local_variable_write_node(node)
      @assigned[node.name] << node.value
      super
    end

    %i[local_variable_operator_write local_variable_or_write local_variable_and_write
       local_variable_target block_local_variable].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        @assigned[node.name] << nil
        super(node)
      end
    end

    # A block parameter may shadow a def parameter: treat its name as assigned.
    def visit_parameters_node(node)
      LocalBindings.parameter_names(node).each { |name| @assigned[name] << nil }
      super
    end

    def self.parameter_names(parameters)
      return [] unless parameters

      all = parameters.requireds + parameters.optionals + parameters.posts + parameters.keywords +
            [ parameters.rest, parameters.keyword_rest, parameters.block ]
      all.filter_map { |param| param.name if param.respond_to?(:name) }
    end
  end

  # Walks one file's AST. Tracks module/class/singleton owners and the enclosing def, so a def is
  # known by "<Owner>#name" or "<Owner>.name" and only the adapter's own plumbing is trusted.
  class Scanner < Prism::Visitor
    include ConstPaths

    attr_reader :findings

    def initialize(file, defined_names)
      super()
      @file = file
      @defined = defined_names
      @owners = []
      @defs = []
      @plumbing_seen = []
      @findings = []
    end

    # --- structure: owners and defs ---

    def visit_module_node(node)
      with_owner(owner_for(node, node.constant_path)) { visit(node.body) }
    end

    def visit_class_node(node)
      visit(node.superclass)
      with_owner(owner_for(node, node.constant_path)) { visit(node.body) }
    end

    def visit_singleton_class_node(node)
      visit(node.expression)
      name = node.expression.is_a?(Prism::SelfNode) ? current_owner_name : "?"
      with_owner(Owner.new(name, true)) { visit(node.body) }
    end

    # A block can define methods on a class this scan cannot name (Class.new { ... }).
    def visit_block_node(node)
      with_owner(Owner.new("?", false)) { super }
    end

    def visit_lambda_node(node)
      with_owner(Owner.new("?", false)) { super }
    end

    def visit_def_node(node)
      info = def_info(node)
      @defs.push(info)
      check_def(node, info)
      super
    ensure
      @defs.pop
    end

    def visit_alias_method_node(node)
      add(node, :dynamic_dispatch, "alias of a method")
      super
    end

    def visit_alias_global_variable_node(node)
      add(node, :dynamic_dispatch, "alias of a global variable")
      super
    end

    def visit_undef_node(node)
      add(node, :dynamic_dispatch, "undef of a method")
      super
    end

    # --- constants ---

    def visit_constant_read_node(node)
      check_constant(node, [ node.name.to_s ])
    end

    def visit_constant_path_node(node)
      path = const_path(node)
      return check_constant(node, path.first) if path

      add(node, :constant, "dynamic constant path (cannot determine what it names)")
      super
    end

    # --- literals ---

    def visit_x_string_node(node)
      add(node, :transport, "shell command")
      super
    end

    def visit_interpolated_x_string_node(node)
      add(node, :transport, "shell command")
      super
    end

    def visit_string_node(node)
      check_operation_marks(node, node.unescaped)
      super
    end

    def visit_symbol_node(node)
      check_operation_marks(node, node.unescaped.to_s)
      add(node, :dynamic_dispatch, "symbol :#{node.unescaped} names request plumbing") if
        SENSITIVE_SYMBOLS.include?(node.unescaped.to_s)
      super
    end

    # --- calls and writes ---

    def visit_call_node(node)
      check_resource_type(node)
      check_id_argument(node)
      check_transport_call(node)
      check_request_sink(node)
      check_require(node)
      check_dynamic_call(node)
      super
    end

    %i[instance_variable_write instance_variable_or_write instance_variable_and_write
       instance_variable_operator_write instance_variable_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_base_url_write(node) if node.name == :@base_url
        super(node)
      end
    end

    private

    def current_def
      @defs.last&.name || "(top)"
    end

    def add(node, kind, detail)
      finding = Finding.new(@file, node.location.start_line, current_def, kind, detail)
      @findings << finding unless @findings.include?(finding)
    end

    def args(node)
      node.arguments&.arguments || []
    end

    def current_owner_name
      @owners.last&.name
    end

    def with_owner(owner)
      @owners.push(owner)
      yield
      nil
    ensure
      @owners.pop
    end

    def owner_for(node, path_node)
      path = const_path(path_node)
      unless path
        add(node, :constant, "class or module with a dynamic name")
        return Owner.new("?", false)
      end
      name = path.first.join("::")
      Owner.new(path.last ? name : [ current_owner_name, name ].compact.join("::"), false)
    end

    def def_info(node)
      bindings = LocalBindings.new
      bindings.visit(node.body)
      params = LocalBindings.parameter_names(node.parameters)
      DefInfo.new(node.name.to_s, qualified_name(node), params, bindings.assigned)
    end

    def qualified_name(node)
      owner = @owners.last
      separator = node.receiver.is_a?(Prism::SelfNode) || owner&.singleton ? "." : "#"
      separator = "?." if node.receiver && !node.receiver.is_a?(Prism::SelfNode)
      "#{owner&.name || 'Object'}#{separator}#{node.name}"
    end

    # The enclosing def when it is an instance def of the adapter class in the adapter file.
    def adapter_def
      info = @defs.last
      info if info && @file == ADAPTER_FILE && info.qualified == "#{ADAPTER_CLASS}##{info.name}"
    end

    def adapter_def?(name)
      adapter_def&.name == name
    end

    def check_def(node, info)
      add(node, :dynamic_dispatch, "def method_missing") if node.name == :method_missing
      return unless @file == ADAPTER_FILE && info.qualified == "#{ADAPTER_CLASS}##{info.name}"
      return unless PLUMBING_DEFS.include?(info.name)

      add(node, :request_sink, "plumbing def #{info.name} defined twice") if @plumbing_seen.include?(info.name)
      @plumbing_seen << info.name
    end

    # --- constants ---

    def check_constant(node, parts)
      name = parts.join("::")
      check_transport_constant(node, parts, name)
      return if EXTERNAL_CONSTANTS.include?(name) || parts.all? { |part| @defined.include?(part) }

      add(node, :constant, "reference to #{name} is neither on the recorded allowlist nor defined in the generic path")
    end

    def check_transport_constant(node, parts, name)
      add(node, :transport, "reference to #{name}") if TRANSPORT_CONSTANTS.include?(parts.first)
      return unless parts.first(2) == %w[Net HTTP]
      return if parts.length == 2 && adapter_def?("build_http")
      return if parts.length == 3 && NET_REQUEST_CLASSES.include?(parts.last) && adapter_def?("execute_http")

      add(node, :transport, "reference to #{name} outside the adapter's transport")
    end

    # --- transport ---

    def check_transport_call(node)
      name = node.name
      receiver = node.receiver
      if PROCESS_CALLS.include?(name) && (receiver.nil? || constant_named?(receiver, "Kernel"))
        add(node, :transport, "call to #{name}")
      end
      add(node, :transport, "call to open") if name == :open
      add(node, :transport, "call to IO.popen") if name == :popen && constant_named?(receiver, "IO")
      check_net_http_call(node)
    end

    def constant_named?(node, name)
      path = node && const_path(node)
      !path.nil? && path.first == [ name ]
    end

    # Only Net::HTTP::Proxy in build_http and Net::HTTP::Get/Post/Put.new in execute_http.
    def check_net_http_call(node)
      path = node.receiver && const_path(node.receiver)&.first
      return unless path&.first(2) == %w[Net HTTP]
      return if node.name == :Proxy && path.length == 2 && adapter_def?("build_http")
      return if node.name == :new && path.length == 3 && NET_REQUEST_CLASSES.include?(path.last) &&
                adapter_def?("execute_http")

      add(node, :transport, "call to #{path.join('::')}.#{node.name}")
    end

    # --- resource_type and id arguments ---

    def check_resource_type(node)
      return unless FHIR_WRAPPERS.include?(node.name)

      first = args(node).first
      if first.is_a?(Prism::StringNode)
        add(node, :resource_type, "#{first.unescaped.inspect} is not a FHIR R4 resource type") unless
          R4_RESOURCE_TYPES.include?(first.unescaped)
      elsif !own_resource_type?(first)
        add(node, :resource_type, "#{node.name} resource type is not a string literal (cannot be determined)")
      end
    end

    # Pass-through is allowed only inside the adapter's own wrapper, for its own parameter.
    def own_resource_type?(arg)
      info = adapter_def
      return false unless info && FHIR_WRAPPERS.map(&:to_s).include?(info.name)

      arg.is_a?(Prism::LocalVariableReadNode) && arg.name == :resource_type && unassigned_parameter?(info, :resource_type)
    end

    def unassigned_parameter?(info, name)
      info.params.include?(name) && info.assigned[name].empty?
    end

    def check_id_argument(node)
      return unless ID_WRAPPERS.include?(node.name)
      return if plain_id?(args(node)[1])

      add(node, :endpoint, "#{node.name} id argument is not a plain id")
    end

    # A local variable, or a string whose only static text is empty or `/$operation`.
    def plain_id?(id)
      case id
      when Prism::LocalVariableReadNode then true
      when Prism::StringNode then id.unescaped.empty? || id.unescaped.match?(ID_SUFFIX)
      when Prism::InterpolatedStringNode then static_parts(id).all? { |text| text.empty? || text.match?(ID_SUFFIX) }
      else false
      end
    end

    def static_parts(node)
      node.parts.grep(Prism::StringNode).map(&:unescaped)
    end

    # --- request sinks and endpoints ---

    def check_request_sink(node)
      sink = node.name
      return unless REQUEST_SINKS.include?(sink)

      if !plain_receiver?(node.receiver)
        add(node, :request_sink, "#{sink} called on a receiver")
      elsif !SINK_CALLERS[adapter_def&.name]&.include?(sink)
        add(node, :request_sink, "#{sink} called outside the adapter's request plumbing")
      end
      add(node, :endpoint, "#{sink} endpoint is not a base_url-relative FHIR R4 path") unless
        endpoint_ok?(sink, args(node)[sink == :execute_http ? 1 : 0])
    end

    def plain_receiver?(receiver)
      receiver.nil? || receiver.is_a?(Prism::SelfNode)
    end

    def endpoint_ok?(sink, url)
      case url
      when Prism::LocalVariableReadNode then sink == :build_http || url_parameter?(url.name)
      when Prism::InterpolatedStringNode then sink != :build_http && base_url_path?(url.parts)
      else false
      end
    end

    # A parameter of the enclosing def; the only reassignment allowed is `url = next_search_url(...)`.
    def url_parameter?(name)
      info = @defs.last
      info&.params&.include?(name) && info.assigned[name].all? { |value| next_search_call?(value) }
    end

    def next_search_call?(value)
      value.is_a?(Prism::CallNode) && value.name == :next_search_url && plain_receiver?(value.receiver)
    end

    # "#{@base_url}/<R4 type or #{resource_type}>..." with no way to climb out of the path.
    def base_url_path?(parts)
      path = parts[1]
      return false unless embedded_base_url?(parts[0]) && path.is_a?(Prism::StringNode)
      return false if parts.grep(Prism::StringNode).any? { |part| unsafe_static?(part.unescaped) }
      return false unless parts.all? { |part| resource_type_use_ok?(part) }

      path.unescaped == "/" ? resource_type_segment?(parts) : literal_type_segment?(path.unescaped, parts)
    end

    def embedded_base_url?(part)
      node = embedded_node(part)
      node.is_a?(Prism::InstanceVariableReadNode) && node.name == :@base_url
    end

    def embedded_node(part)
      return nil unless part.is_a?(Prism::EmbeddedStatementsNode)

      body = part.statements&.body
      body.first if body&.length == 1
    end

    def unsafe_static?(text)
      text.include?("//") || text.include?("\\") || text.include?(";") || text.match?(/%2e/i) ||
        text.split("/", -1).any? { |segment| [ ".", ".." ].include?(segment) }
    end

    # An embedded `resource_type` must be the def's own parameter, never reassigned in it.
    def resource_type_use_ok?(part)
      node = embedded_node(part)
      return true unless node.is_a?(Prism::LocalVariableReadNode) && node.name == :resource_type

      !@defs.last.nil? && unassigned_parameter?(@defs.last, :resource_type)
    end

    def resource_type_segment?(parts)
      node = embedded_node(parts[2])
      node.is_a?(Prism::LocalVariableReadNode) && node.name == :resource_type && segment_boundary?(parts[3])
    end

    def segment_boundary?(part)
      part.nil? || (part.is_a?(Prism::StringNode) && part.unescaped.start_with?("/", "?"))
    end

    def literal_type_segment?(path, parts)
      match = path.match(R4_PATH)
      !match.nil? && (match[1] || parts.length == 2)
    end

    # --- @base_url ---

    def check_base_url_write(node)
      return if @file == ADAPTER_FILE && @defs.last&.qualified == "#{ADAPTER_CLASS}#initialize"

      add(node, :endpoint, "@base_url written outside #{ADAPTER_CLASS}#initialize")
    end

    # --- require ---

    def check_require(node)
      name = node.name
      return unless %i[require require_relative load autoload].include?(name)

      first = args(node).first
      if %i[load autoload].include?(name)
        add(node, :require, "#{name} is not allowed in the generic path")
      elsif !first.is_a?(Prism::StringNode)
        add(node, :require, "#{name} with a non-literal argument")
      elsif !REQUIRE_ALLOWLIST.include?(first.unescaped)
        add(node, :require, "#{name} #{first.unescaped.inspect} is not on the allowlist")
      end
    end

    # --- dynamic dispatch ---

    def check_dynamic_call(node)
      name = node.name
      add(node, :dynamic_dispatch, "dynamic dispatch via #{name}") if DYNAMIC_CALLS.include?(name)
      if name == :instance_variable_set
        add(node, :endpoint, "instance_variable_set can repoint @base_url")
      elsif %i[attr_writer attr_accessor].include?(name) && args(node).any? { |arg| symbol_named?(arg, "base_url") }
        add(node, :endpoint, "#{name} :base_url allows writing @base_url")
      end
    end

    def symbol_named?(node, name)
      node.is_a?(Prism::SymbolNode) && node.unescaped.to_s == name
    end

    # --- operation ---

    # Every `$` or `%24` must introduce a standard operation that ends the text or is followed by / or ?.
    def check_operation_marks(node, text)
      text.to_enum(:scan, OPERATION_MARK).map { Regexp.last_match }.each do |mark|
        rest = text[mark.end(0)..]
        next if standard_operation_at?(rest)

        add(node, :operation, "`#{mark[0]}` in #{text.inspect} is not followed by a standard FHIR operation")
      end
    end

    def standard_operation_at?(rest)
      STANDARD_OPERATIONS.any? do |operation|
        rest.start_with?(operation) && (rest.length == operation.length || "/?".include?(rest[operation.length]))
      end
    end
  end
end
