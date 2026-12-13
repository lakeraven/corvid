# frozen_string_literal: true

require "prism"
require "yaml"
require "date"
require "set"
require "digest"

# Static check for the stock-FHIR boundary (#551, first slice).
#
# The generic adapter path (GENERIC_PATH) may reach only the certified-API surface: FHIR R4
# resources, standard operations, and the adapter's own HTTP plumbing. Anything else is a
# finding, and a finding fails the check unless the exception registry
# (config/fhir_boundary_exceptions.yml) declares it with a justification and a sunset date.
#
# The check is syntactic and allowlist-based. It reads source with Prism and cannot see what a
# value holds at run time, so it fails closed on anything it cannot determine: a file it cannot
# read or parse, a registry it cannot load, an expired or stale entry, a resource type or id it
# cannot determine. Errors are never exemptible. The request-building plumbing of the adapter is
# pinned by fingerprint (config/fhir_boundary_plumbing.yml), so editing it is a reviewed act.
# The per-source conformance matrix is a later slice.
module FhirBoundary
  GENERIC_PATH = %w[
    lib/corvid/adapters/base.rb
    lib/corvid/adapters/fhir_adapter.rb
    lib/corvid/fhir_reference.rb
    lib/corvid/value_objects.rb
    lib/corvid/adapter_error.rb
  ].freeze

  REGISTRY_PATH = "config/fhir_boundary_exceptions.yml"
  PLUMBING_PATH = "config/fhir_boundary_plumbing.yml"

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
                     constant plumbing state].freeze

  ADAPTER_FILE = "lib/corvid/adapters/fhir_adapter.rb"
  ADAPTER_CLASS = "Corvid::Adapters::FhirAdapter"

  # Instance defs of the adapter that build, route or send requests. Each is pinned by fingerprint
  # in PLUMBING_PATH; a def with one of these names anywhere else is a finding.
  # read_medication and the medication_* helpers validate the id that ID_LOCALS trusts.
  PLUMBING = %w[
    fhir_read fhir_search collect_search_pages fetch_bundle_page next_search_url next_link_href
    resolve_search_url same_origin_url? path_under_base? dot_segment_path? forbidden_next_path?
    fhir_create fhir_update http_get http_post http_put execute_http build_http
    require_credential_scope! require_secure_transport! resolve_bearer_token initialize
    read_medication medication_id_from_reference medication_reference_prefix medication_id_token?
  ].freeze

  # The only classes and modules the generic path may define (recorded from the real tree).
  NAMESPACES = %w[
    Corvid Corvid::Adapters Corvid::Adapters::Base Corvid::Adapters::FhirAdapter
    Corvid::Adapters::FhirAdapter::TokenSourceError Corvid::Adapters::FhirAdapter::InsecureTransportError
    Corvid::Adapters::FhirAdapter::CredentialScopeError Corvid::FhirReference Corvid::AdapterError
    Corvid::AdapterError::Transient Corvid::AdapterError::Permanent
  ].freeze

  # Every constant the real generic path references from outside itself (recorded allowlist).
  # A constant defined inside the generic path files resolves by its full name instead.
  EXTERNAL_CONSTANTS = %w[
    ArgumentError Array Data Date Encoding Encoding::UTF_8 EncodingError Float Hash IOError IPAddr
    IPAddr::Error Integer JSON JSON::ParserError Net::HTTP Net::HTTP::Get Net::HTTP::Post Net::HTTP::Put
    Net::HTTPBadResponse Net::HTTPCreated Net::HTTPHeaderSyntaxError Net::HTTPSuccess Net::ProtocolError
    NotImplementedError Numeric OpenSSL::SSL::SSLError OpenSSL::SSL::VERIFY_PEER Regexp SocketError
    StandardError String Symbol SystemCallError Time Timeout::Error TypeError URI URI::Error
    URI::InvalidURIError ZeroDivisionError Zlib::Error
  ].freeze

  # The instance variables the real adapter uses. Any other one is state the check cannot vouch for.
  INSTANCE_VARIABLES = %i[
    @allow_insecure_http @base_url @bearer_token @ca_file @ca_path @default_headers @open_timeout
    @proxy_uri @read_timeout @token_source
  ].freeze

  # Method calls the real tree makes on those variables, as [ivar, method, argument count].
  # Any other call on one (a write through []=, merge!, a call with an argument) is a finding.
  IVAR_CALLS = [
    [ :@base_url, :inspect, 0 ], [ :@bearer_token, :nil?, 0 ],
    [ :@default_headers, :any?, 0 ], [ :@default_headers, :each, 0 ],
    [ :@proxy_uri, :host, 0 ], [ :@proxy_uri, :password, 0 ], [ :@proxy_uri, :port, 0 ],
    [ :@proxy_uri, :user, 0 ], [ :@token_source, :call, 0 ], [ :@token_source, :nil?, 0 ]
  ].freeze

  # Locals the real tree passes as a resource id although they are not parameters, as
  # [qualified def, local, the one receiverless call it is assigned from]. The token check lives in
  # that callee (it rejects "/", "?" and "#"); any other local used as an id is a finding.
  ID_LOCALS = [
    [ "Corvid::Adapters::FhirAdapter#bundled_medication", :id, :medication_id_from_reference ]
  ].freeze

  FHIR_WRAPPERS = %i[fhir_read fhir_search fhir_create fhir_update references_from_search
                     list_search_resources clinical_search validated_search].freeze
  # Defs whose names are reserved for their one instance def in the adapter.
  RESERVED_DEFS = (PLUMBING + FHIR_WRAPPERS.map(&:to_s)).freeze
  # Wrappers whose second argument is a resource id, and the argument's position.
  ID_WRAPPERS = { fhir_read: [ 1 ], fhir_update: [ 1 ] }.freeze
  TRANSPORT_CONSTANTS = %w[Faraday HTTParty RestClient Excon Typhoeus HTTPX HTTP HTTPClient Socket
                           TCPSocket UDPSocket OpenURI Curl].freeze
  NET_REQUEST_CLASSES = %w[Get Post Put].freeze
  HTTP_VERBS = %i[get post put patch head options request request_get request_post request_put
                  request_head send_request start read].freeze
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
  SENSITIVE_SYMBOLS = (REQUEST_SINKS + FHIR_WRAPPERS).map(&:to_s).freeze
  REQUIRE_ALLOWLIST = %w[net/http json uri ipaddr date time bigdecimal openssl zlib corvid/adapters/base
                         corvid/value_objects corvid/fhir_reference corvid/adapter_error].freeze
  DYNAMIC_CALLS = %i[send public_send __send__ eval instance_eval class_eval module_eval instance_exec
                     define_method const_get const_set const_source_location constantize
                     safe_constantize method alias_method instance_method public_instance_method
                     public_method singleton_method bind bind_call to_proc instance_variable_set
                     instance_variable_get define_singleton_method class_exec module_exec remove_method
                     undef_method method_missing respond_to_missing? binding local_variable_set
                     local_variable_get].freeze
  MIXIN_CALLS = %i[include prepend extend].freeze
  ATTR_CALLS = %i[attr attr_reader attr_writer attr_accessor].freeze
  # Lexer tokens that carry no meaning, dropped before a def is fingerprinted.
  IGNORED_TOKENS = %i[COMMENT NEWLINE IGNORED_NEWLINE EMBDOC_BEGIN EMBDOC_LINE EMBDOC_END EOF
                      __END__].freeze

  OPERATION_MARK = /\$|%24/
  ID_SUFFIX = %r{\A/\$[A-Za-z0-9_-]+\z}
  R4_PATH = %r{\A/(?:#{R4_RESOURCE_TYPES.join('|')})(?:([/?])|\z)}
  ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/
  SHA256_HEX = /\A\h{64}\z/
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

    # The full name a class or module definition gets inside the given enclosing scopes; nil if dynamic.
    def scope_name(path_node, scopes)
      segments, rooted = const_path(path_node)
      return nil unless segments

      name = segments.join("::")
      rooted ? name : [ scopes.last, name ].compact.join("::")
    end

    # The defined full name a reference resolves to: enclosing scopes innermost-out, then top level.
    def resolve(name, rooted, scopes, defined)
      candidates = rooted ? [ name ] : scopes.reverse.map { |scope| "#{scope}::#{name}" } + [ name ]
      candidates.find { |candidate| defined.include?(candidate) }
    end
  end

  # Full names of the modules, classes and constants the generic path files define themselves.
  class DefinedNames < Prism::Visitor
    include ConstPaths

    def initialize(names)
      super()
      @names = names
      @scopes = []
    end

    def visit_class_node(node)
      define_scope(node) { super }
    end

    def visit_module_node(node)
      define_scope(node) { super }
    end

    %i[constant_write constant_or_write constant_and_write constant_operator_write
       constant_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        @names << [ @scopes.last, node.name.to_s ].compact.join("::")
        super(node)
      end
    end

    %i[constant_path_write constant_path_or_write constant_path_and_write
       constant_path_operator_write constant_path_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        define_path(node.respond_to?(:target) ? node.target : node)
        super(node)
      end
    end

    private

    def define_scope(node)
      name = scope_name(node.constant_path, @scopes) || "?"
      @names << name
      @scopes.push(name)
      yield
    ensure
      @scopes.pop
    end

    # `Parent::NAME = ...` defines NAME only when Parent is already a defined name.
    def define_path(target)
      parent = target.parent && const_path(target.parent)
      segment = path_segment(target)
      return unless parent && segment

      full = resolve(parent.first.join("::"), parent.last, @scopes, @names)
      @names << "#{full}::#{segment}" if full
    end
  end

  # Positional parameter names and local assignments of a def or block body.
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

  # The calls a def body makes, not descending into nested defs.
  class BodyCalls < Prism::Visitor
    attr_reader :calls

    def initialize
      super()
      @calls = []
    end

    def visit_def_node(_node); end

    def visit_call_node(node)
      @calls << node
      super
    end
  end

  # Which defs of a file forward one of their own parameters, unchanged, into the id argument of
  # fhir_read/fhir_update, directly or through other such defs: { def name => [ argument index ] }.
  class Forwarders < Prism::Visitor
    DefCalls = Struct.new(:name, :positional, :assigned, :calls)

    def self.of(program)
      collector = new
      collector.visit(program)
      collector.resolve
    end

    def initialize
      super()
      @defs = []
    end

    def visit_def_node(node)
      bindings = LocalBindings.new.tap { |walker| walker.visit(node.body) }
      calls = BodyCalls.new.tap { |walker| walker.visit(node.body) }.calls
      @defs << DefCalls.new(node.name, positional_names(node.parameters), bindings.assigned, calls)
      super
    end

    # Grows the set of id-forwarding defs until no def adds another.
    def resolve
      sinks = ID_WRAPPERS.transform_values(&:dup)
      loop do
        grown = grow(sinks)
        return sinks if grown == sinks

        sinks = grown
      end
    end

    private

    def positional_names(parameters)
      return [] unless parameters

      (parameters.requireds + parameters.optionals).map { |param| param.name if param.respond_to?(:name) }
    end

    def grow(sinks)
      result = sinks.transform_values(&:dup)
      @defs.each do |definition|
        definition.calls.each do |call|
          forwarded_indexes(definition, call, sinks).each { |index| (result[definition.name] ||= []) << index }
        end
      end
      result.transform_values { |indexes| indexes.uniq.sort }
    end

    def forwarded_indexes(definition, call, sinks)
      (sinks[call.name] || []).filter_map do |index|
        arg = call.arguments&.arguments&.at(index)
        next unless arg.is_a?(Prism::LocalVariableReadNode) && definition.assigned[arg.name].empty?

        definition.positional.index(arg.name)
      end
    end
  end

  # --- the check -----------------------------------------------------------------------------

  def self.check(root:, files:, registry:, today:, plumbing: PLUMBING_PATH)
    errors = input_errors(files, today)
    return failure(errors, registry) if errors.any?

    parsed = files.to_h { |file| [ file, parse_file(root, file, errors) ] }.compact
    scanners = scan_all(parsed, errors)
    findings = scanners.values.flat_map(&:findings) + plumbing_findings(root, plumbing, parsed, scanners, errors)
    entries = load_registry(root, registry, today, errors)
    remaining = apply_registry(entries, findings, errors, stale_check: errors.none? { |e| e.start_with?("source ") })
    Result.new(remaining, errors, build_message(remaining, errors, registry))
  rescue StandardError, SystemStackError => e
    failure([ "FHIR boundary check could not run (#{e.class})" ], registry)
  end

  # { def name => SHA256 of its tokens } for the pinned plumbing defs of the tree under root.
  def self.fingerprints(root:)
    program, tokens = parse_source(File.binread(File.join(root, ADAPTER_FILE)))
    scanner = Scanner.new(ADAPTER_FILE, Set.new).tap { |s| s.visit(program) }
    PLUMBING.filter_map { |name| [ name, fingerprint(tokens, scanner.pinned[name]) ] if scanner.pinned[name] }.to_h
  end

  # SHA256 of a def's lexer token values (comments and whitespace dropped), joined with one space.
  def self.fingerprint(tokens, node)
    range = node.location.start_offset...node.location.end_offset
    values = tokens.filter_map do |token, _state|
      token.value if range.cover?(token.location.start_offset) && !IGNORED_TOKENS.include?(token.type)
    end
    Digest::SHA256.hexdigest(values.join(" "))
  end

  def self.failure(errors, registry)
    Result.new([], errors, build_message([], errors, registry.to_s))
  end

  def self.input_errors(files, today)
    errors = []
    if files.is_a?(Array) && !files.empty? && files.all?(String)
      errors << "files must include #{ADAPTER_FILE} (its plumbing is pinned)" unless files.include?(ADAPTER_FILE)
    else
      errors << "files must be a non-empty Array of repo-relative path Strings"
    end
    errors << "today must be a Date" unless today.instance_of?(Date)
    errors
  end

  # [program, tokens] of a source; raises when it does not parse.
  def self.parse_source(source)
    source = source.dup.force_encoding(Encoding::UTF_8)
    raise ArgumentError, "source is not valid UTF-8" unless source.valid_encoding?

    result = Prism.parse_lex(source)
    first = result.errors.first
    raise ArgumentError, "line #{first.location.start_line}: #{first.message}" if first

    result.value
  end

  # [program, tokens], or nil with an error naming the file (a file is never skipped silently).
  def self.parse_file(root, file, errors)
    parse_source(File.binread(File.join(root, file)))
  rescue SystemCallError, IOError => e
    source_error(errors, file, "is missing or unreadable (#{e.class})")
  rescue ArgumentError => e
    source_error(errors, file, "does not parse (#{e.message})")
  rescue StandardError, SystemStackError => e
    source_error(errors, file, "could not be read (#{e.class})")
  end

  def self.source_error(errors, file, text)
    errors << "source #{file} #{text}"
    nil
  end

  # One Scanner per file that scanned; a file that cannot be scanned is an error naming it.
  def self.scan_all(parsed, errors)
    defined = Set.new
    parsed.each do |file, (program, _tokens)|
      guarded(file, errors) { DefinedNames.new(defined).visit(program) }
    end
    parsed.to_h do |file, (program, _tokens)|
      [ file, guarded(file, errors) { Scanner.new(file, defined).tap { |scanner| scanner.visit(program) } } ]
    end.compact
  end

  def self.guarded(file, errors)
    yield
  rescue StandardError, SystemStackError => e
    errors << "source #{file} could not be scanned (#{e.class})"
    nil
  end

  # --- pinned plumbing -----------------------------------------------------------------------

  # A :plumbing finding for every pinned def whose fingerprint differs from the recorded one.
  def self.plumbing_findings(root, path, parsed, scanners, errors)
    recorded = load_plumbing(root, path, errors)
    scanner = scanners[ADAPTER_FILE]
    return [] unless scanner

    tokens = parsed.fetch(ADAPTER_FILE).last
    PLUMBING.filter_map do |name|
      node = scanner.pinned[name]
      if node.nil?
        errors << "pinned plumbing def #{name} is missing from #{ADAPTER_FILE}"
        next
      end
      next if recorded.nil? || recorded[name] == fingerprint(tokens, node)

      Finding.new(ADAPTER_FILE, node.location.start_line, name, :plumbing,
                  "pinned plumbing def #{name} differs from its recorded fingerprint " \
                  "(review the change, then regenerate #{path})")
    end
  end

  # { def name => fingerprint } from the plumbing file; nil, with errors, when it is not usable.
  def self.load_plumbing(root, path, errors)
    loaded = load_yaml(root, path, "plumbing", errors)
    return nil unless loaded

    data = loaded.first
    recorded = data.is_a?(Hash) && data.keys == [ "plumbing" ] ? data["plumbing"] : nil
    unless recorded.is_a?(Hash) && recorded.all? { |name, sha| fingerprint_entry?(name, sha) }
      errors << "plumbing #{path}: must be a Hash with one key `plumbing` mapping def names to SHA256 hex digests"
      return nil
    end
    problems = (recorded.keys - PLUMBING).map { |name| "plumbing #{path}: unknown def `#{name}`" } +
               (PLUMBING - recorded.keys).map { |name| "plumbing #{path}: no fingerprint for `#{name}`" }
    errors.concat(problems)
    problems.empty? ? recorded : nil
  end

  def self.fingerprint_entry?(name, sha)
    name.is_a?(String) && sha.is_a?(String) && sha.match?(SHA256_HEX)
  end

  # --- registry ------------------------------------------------------------------------------

  # Returns the valid, unexpired entries as [location, kind] pairs; appends every problem to errors.
  def self.load_registry(root, registry, today, errors)
    loaded = load_yaml(root, registry, "registry", errors)
    return [] unless loaded

    data = loaded.first
    registry_shape?(data, registry, errors) ? registry_entries(data, registry, today, errors) : []
  end

  # [data] for the one YAML document of a file, loaded safely; nil, with errors, when it is not usable.
  def self.load_yaml(root, path, label, errors)
    text = File.read(File.join(root, path))
    stream = Psych.parse_stream(text)
    unless stream.children.length == 1
      errors << "#{label} #{path} must hold exactly one YAML document (found #{stream.children.length})"
      return nil
    end
    duplicates = duplicate_keys(stream.children.first)
    duplicates.each { |key| errors << "#{label} #{path}: duplicate key `#{key}`" }
    [ YAML.safe_load(text, permitted_classes: [ Date ]) ] if duplicates.empty?
  rescue StandardError, SyntaxError => e
    errors << "#{label} #{path} cannot be loaded (#{e.class}: #{e.message.lines.first&.strip})"
    nil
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

  # --- the scanner ---------------------------------------------------------------------------

  Owner = Struct.new(:name, :singleton)
  DefInfo = Struct.new(:name, :qualified, :params, :assigned)
  BlockFrame = Struct.new(:params, :assigned)

  # One module per kind of rule; the Scanner below only decides which node reaches which rule.
  module Rules
    # Who owns a def, and which defs are the adapter's pinned plumbing.
    module Structure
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

      def with_owner(owner)
        @owners.push(owner)
        yield
        nil
      ensure
        @owners.pop
      end

      # A class or module body: its full name is both its def owner and a constant lookup scope.
      def enter_namespace(node)
        name = scope_name(node.constant_path, @scopes)
        check_namespace(node, name)
        @scopes.push(name || "?")
        with_owner(Owner.new(name || "?", false)) { yield }
      ensure
        @scopes.pop
      end

      def def_info(node)
        bindings = LocalBindings.new.tap { |walker| walker.visit(node.body) }
        DefInfo.new(node.name.to_s, qualified_name(node), LocalBindings.parameter_names(node.parameters),
                    bindings.assigned)
      end

      def qualified_name(node)
        owner = @owners.last
        separator = node.receiver.is_a?(Prism::SelfNode) || owner&.singleton ? "." : "#"
        separator = "?." if node.receiver && !node.receiver.is_a?(Prism::SelfNode)
        "#{owner&.name || 'Object'}#{separator}#{node.name}"
      end

      # The adapter's own instance def (in the adapter file), the only home of an allowlisted name.
      def adapter_instance_def?(info)
        @file == ADAPTER_FILE && info.qualified == "#{ADAPTER_CLASS}##{info.name}"
      end

      # The enclosing def when it is an instance def of the adapter class in the adapter file.
      def adapter_def
        info = @defs.last
        info if info && adapter_instance_def?(info)
      end

      def adapter_def?(name)
        adapter_def&.name == name
      end

      # `initialize` is every class's constructor: only the adapter's own is reserved.
      def reserved_def?(info)
        RESERVED_DEFS.include?(info.name) && (info.name != "initialize" || adapter_instance_def?(info))
      end

      # Protects the pinned plumbing: a def named like it elsewhere, or a second one, could shadow it.
      def check_def(node, info)
        add(node, :dynamic_dispatch, "def method_missing") if node.name == :method_missing
        return unless reserved_def?(info)

        if !adapter_instance_def?(info)
          add(node, :plumbing, "def #{info.name} is named like pinned plumbing but is not the adapter's own def")
        elsif !@seen.add?(info.name)
          add(node, :plumbing, "def #{info.name} is defined twice in the adapter")
        elsif PLUMBING.include?(info.name)
          @pinned[info.name] = node
        end
      end

      # A super call could reach a replaced plumbing method.
      def check_super(node)
        info = @defs.last
        add(node, :dynamic_dispatch, "super inside #{info.name}") if info && reserved_def?(info)
      end
    end

    # Which constants may be referenced, and which classes and modules may be defined.
    module Constants
      private

      # Protects the namespace: a forward-declared or mis-nested class could capture later references.
      def check_namespace(node, name)
        return if name && NAMESPACES.include?(name)

        detail = name ? "#{name} is not a namespace the generic path may define" : "dynamic class or module name"
        add(node, :constant, detail)
      end

      # Protects against references to vendor SDKs: a name must be defined here or recorded as external.
      def check_constant(node, parts, rooted)
        name = parts.join("::")
        check_transport_constant(node, parts, name)
        return if resolve(name, rooted, @scopes, @defined) || EXTERNAL_CONSTANTS.include?(name)

        add(node, :constant, "reference to #{name} is neither defined in the generic path nor allowlisted")
      end

      # Protects the transport: Net::HTTP belongs to build_http and its request classes to execute_http.
      def check_transport_constant(node, parts, name)
        add(node, :transport, "reference to #{name}") if TRANSPORT_CONSTANTS.include?(parts.first)
        return unless parts.first(2) == %w[Net HTTP]
        return if parts.length == 2 && adapter_def?("build_http")
        return if parts.length == 3 && NET_REQUEST_CLASSES.include?(parts.last) && adapter_def?("execute_http")

        add(node, :transport, "reference to #{name} outside the adapter's transport")
      end

      def constant_named?(node, name)
        path = node && const_path(node)
        !path.nil? && path.first == [ name ]
      end
    end

    # Calls that reach the network or the operating system.
    module Transport
      private

      def check_transport_call(node)
        check_http_verb(node)
        check_process_call(node)
        check_net_http_call(node)
        add(node, :transport, "call to open") if node.name == :open
        add(node, :transport, "call to IO.popen") if node.name == :popen && constant_named?(node.receiver, "IO")
      end

      # Protects the transport: an HTTP verb on any receiver is a request, but for the adapter's one send.
      def check_http_verb(node)
        return unless HTTP_VERBS.include?(node.name)
        return if adapter_request_call?(node)

        add(node, :transport, "call to #{node.name} (an HTTP verb on any receiver)")
      end

      # Exactly `build_http(uri).request(request)` inside execute_http.
      def adapter_request_call?(node)
        inner = node.receiver
        node.name == :request && adapter_def?("execute_http") && single_local_arg?(node) &&
          inner.is_a?(Prism::CallNode) && inner.name == :build_http && inner.receiver.nil? && single_local_arg?(inner)
      end

      def single_local_arg?(node)
        args(node).length == 1 && local_read?(args(node).first)
      end

      def local_read?(node)
        node.is_a?(Prism::LocalVariableReadNode)
      end

      # Protects against shelling out: these run a process whatever they are given.
      def check_process_call(node)
        return unless PROCESS_CALLS.include?(node.name)
        receiver = node.receiver
        return unless receiver.nil? || receiver.is_a?(Prism::SelfNode) || constant_named?(receiver, "Kernel")

        add(node, :transport, "call to #{node.name}")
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
    end

    # Request sinks and the URLs handed to them.
    module Sinks
      private

      # Protects the request path: only the adapter's own plumbing may call a sink, with a safe URL.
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

      def unassigned_parameter?(info, name)
        info.params.include?(name) && info.assigned[name].empty?
      end
    end

    # FHIR wrapper calls: which resource type, and which id, they may be given.
    module Wrappers
      private

      # Protects the resource type: a wrapper takes an R4 literal, or the adapter's own pass-through.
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

        local_read?(arg) && arg.name == :resource_type && unassigned_parameter?(info, :resource_type)
      end

      # Protects the id: it goes into the request path, so it must be a parameter, never built here.
      def check_id_argument(node)
        (@forwarders[node.name] || []).each do |index|
          next if plain_id?(args(node)[index])

          add(node, :endpoint, "#{node.name} id argument is not a parameter or a plain `/$operation` suffix")
        end
      end

      def plain_id?(id)
        case id
        when Prism::LocalVariableReadNode then unassigned_local?(id.name) || recorded_id_local?(id.name)
        when Prism::StringNode then id_text?(id.unescaped)
        when Prism::InterpolatedStringNode then id.parts.all? { |part| id_part?(part) }
        else false
        end
      end

      def id_part?(part)
        return id_text?(part.unescaped) if part.is_a?(Prism::StringNode)

        node = embedded_node(part)
        !node.nil? && plain_id?(node)
      end

      def id_text?(text)
        text.empty? || text.match?(ID_SUFFIX)
      end

      # A local the real tree derives an id from, assigned once from the one recorded call.
      def recorded_id_local?(name)
        info = @defs.last
        return false unless info && @file == ADAPTER_FILE

        entry = ID_LOCALS.find { |qualified, local, _| [ qualified, local ] == [ info.qualified, name ] }
        return false unless entry

        values = info.assigned[name]
        values.length == 1 && values.first.is_a?(Prism::CallNode) && values.first.receiver.nil? &&
          values.first.name == entry.last
      end

      # A def parameter never assigned in its def, or a block parameter never assigned in its block.
      def unassigned_local?(name)
        frame = @frames.reverse.find { |candidate| candidate.params.include?(name) }
        !frame.nil? && frame.assigned[name].empty?
      end
    end

    # Instance variables, globals and attribute macros.
    module State
      private

      # Protects the adapter's state: only the listed ivars exist, written in initialize, used as recorded.
      def check_ivar(node, write:)
        unless INSTANCE_VARIABLES.include?(node.name)
          return add(node, :state, "instance variable #{node.name} is not one of the adapter's")
        end
        return unless write && !initializing?

        add(node, :state, "#{node.name} written outside #{ADAPTER_CLASS}#initialize")
      end

      def initializing?
        @file == ADAPTER_FILE && @defs.last&.qualified == "#{ADAPTER_CLASS}#initialize"
      end

      # A call on a listed ivar must be one the real tree makes (recorded by ivar, method, argument count).
      def check_ivar_call(node)
        receiver = node.receiver
        return unless receiver.is_a?(Prism::InstanceVariableReadNode) && INSTANCE_VARIABLES.include?(receiver.name)
        return if IVAR_CALLS.include?([ receiver.name, node.name, args(node).length ])

        add(node, :state, "#{node.name} called on #{receiver.name} is not a recorded use")
      end

      # `@h[k] ||= v`, `@h.x += 1` and multiple assignment through a listed ivar are writes through it.
      def check_ivar_receiver_write(node)
        return unless node.receiver.is_a?(Prism::InstanceVariableReadNode)

        add(node, :state, "write through #{node.receiver.name}")
      end

      def check_global(node)
        add(node, :state, "global variable #{node.name}")
      end

      # Protects against hidden state: no writers, and readers only for the listed ivars.
      def check_attr(node)
        return unless ATTR_CALLS.include?(node.name)

        if node.name == :attr_reader
          args(node).each { |arg| add(node, :state, "attr_reader of an unlisted ivar") unless listed_reader?(arg) }
        else
          add(node, :state, "#{node.name} defines state the check cannot vouch for")
        end
      end

      def listed_reader?(arg)
        arg.is_a?(Prism::SymbolNode) && INSTANCE_VARIABLES.include?(:"@#{arg.unescaped}")
      end
    end

    # Dispatch the check cannot follow, requires, and FHIR operation names.
    module Dispatch
      private

      def check_dispatch_call(node)
        name = node.name
        add(node, :dynamic_dispatch, "dynamic dispatch via #{name}") if DYNAMIC_CALLS.include?(name)
        add(node, :dynamic_dispatch, "#{name} with an argument") if MIXIN_CALLS.include?(name) && args(node).any?
        add(node, :endpoint, "instance_variable_set can repoint @base_url") if name == :instance_variable_set
      end

      # Protects the load path: only the allowlisted libraries may be required.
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

      # Every `$` or `%24` must introduce a standard operation that ends the text or is followed by / or ?.
      def check_operation_marks(node, text)
        text.to_enum(:scan, OPERATION_MARK).map { Regexp.last_match }.each do |mark|
          next if standard_operation_at?(text[mark.end(0)..])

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

  # Walks one file's AST. Tracks class/module owners, the enclosing def and block, and hands each
  # node to the rules (see Rules) that apply to it.
  class Scanner < Prism::Visitor
    include ConstPaths
    include Rules::Structure
    include Rules::Constants
    include Rules::Transport
    include Rules::Sinks
    include Rules::Wrappers
    include Rules::State
    include Rules::Dispatch

    # The first instance def of each pinned plumbing name, by name.
    attr_reader :findings, :pinned

    def initialize(file, defined_names)
      super()
      @file = file
      @defined = defined_names
      @owners = []
      @scopes = []
      @defs = []
      @frames = []
      @forwarders = ID_WRAPPERS
      @seen = Set.new
      @pinned = {}
      @findings = []
    end

    def visit_program_node(node)
      @forwarders = Forwarders.of(node)
      super
    end

    # --- structure ---

    def visit_module_node(node)
      enter_namespace(node) { visit(node.body) }
    end

    def visit_class_node(node)
      visit(node.superclass)
      enter_namespace(node) { visit(node.body) }
    end

    def visit_singleton_class_node(node)
      visit(node.expression)
      name = node.expression.is_a?(Prism::SelfNode) ? @owners.last&.name : "?"
      with_owner(Owner.new(name, true)) { visit(node.body) }
    end

    # A block can define methods on a class this scan cannot name (Class.new { ... }).
    def visit_block_node(node)
      in_block(node) { super }
    end

    def visit_lambda_node(node)
      in_block(node) { super }
    end

    def visit_def_node(node)
      info = def_info(node)
      @defs.push(info)
      check_def(node, info)
      with_frames([ info ]) { super }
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

    %i[super forwarding_super].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_super(node)
        super(node)
      end
    end

    # --- constants ---

    def visit_constant_read_node(node)
      check_constant(node, [ node.name.to_s ], false)
    end

    def visit_constant_path_node(node)
      path = const_path(node)
      return check_constant(node, *path) if path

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

    # --- calls ---

    def visit_call_node(node)
      check_resource_type(node)
      check_id_argument(node)
      check_transport_call(node)
      check_request_sink(node)
      check_require(node)
      check_dispatch_call(node)
      check_ivar_call(node)
      check_attr(node)
      super
    end

    # --- state ---

    %i[instance_variable_read instance_variable_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_ivar(node, write: kind != :instance_variable_read)
        super(node)
      end
    end

    %i[instance_variable_write instance_variable_or_write instance_variable_and_write
       instance_variable_operator_write].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_ivar(node, write: true)
        super(node)
      end
    end

    %i[global_variable_read global_variable_write global_variable_or_write global_variable_and_write
       global_variable_operator_write global_variable_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_global(node)
        super(node)
      end
    end

    %i[index_or_write index_and_write index_operator_write index_target call_or_write call_and_write
       call_operator_write call_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_ivar_receiver_write(node)
        super(node)
      end
    end

    private

    def in_block(node)
      parameters = node.parameters.respond_to?(:parameters) ? node.parameters.parameters : nil
      bindings = LocalBindings.new.tap { |walker| walker.visit(node.body) }
      frame = BlockFrame.new(LocalBindings.parameter_names(parameters), bindings.assigned)
      @frames.push(frame)
      with_owner(Owner.new("?", false)) { yield }
    ensure
      @frames.pop
    end

    # A def starts a fresh set of locals.
    def with_frames(frames)
      saved = @frames
      @frames = frames
      yield
    ensure
      @frames = saved
    end
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV == [ "--fingerprints" ]
    puts({ "plumbing" => FhirBoundary.fingerprints(root: File.expand_path("..", __dir__)) }.to_yaml)
  else
    warn "usage: ruby tools/fhir_boundary.rb --fingerprints   (prints the pinned plumbing fingerprints as YAML)"
    exit 2
  end
end
