# frozen_string_literal: true

require "prism"
require "yaml"
require "date"
require "set"
require "digest"

# Static check for the stock-FHIR boundary (#551, first slice).
#
# The generic adapter path (GENERIC_PATH: the adapter, Base, the port modules Base includes, and
# their helpers) may reach only the certified-API surface: FHIR R4
# resources, standard operations, and the adapter's own HTTP plumbing. Anything else is a
# finding, and a finding fails the check unless the exception registry
# (config/fhir_boundary_exceptions.yml) declares it with a justification and a sunset date.
#
# The check is syntactic and allowlist-based. It reads source with Prism and cannot see what a
# value holds at run time, so it fails closed on anything it cannot determine: a file it cannot
# read or parse, a registry it cannot load, an expired or stale entry, a resource type or id it
# cannot determine. Errors are never exemptible. The request-building plumbing of the adapter, the
# defs it calls and the constants it reads are pinned by fingerprint
# (config/fhir_boundary_plumbing.yml), so editing any of them is a reviewed act.
# The per-source conformance matrix is a later slice.
#
# Threat model: accidental vendor coupling in the generic path by contributors working in good
# faith. The check catches direct vendor surface (resource types, operations, endpoints,
# transports, constants, requires, state) and ids passed through locals and pinned helpers.
# Deliberate evasion by someone with commit access is out of scope: review catches that.
#
# Known limits (accepted residuals, not closed by design):
# - Forwarders outside the adapter's instance defs: id provenance is followed only through
#   FhirAdapter instance defs, so a def in Base, a port module, a singleton or top-level def, or a
#   def inside a block that forwards a built id to fhir_read is not followed. Out of scope because
#   wrapping an id in a def outside the adapter to reach a vendor path is a deliberate act.
# - In-place mutation of an id outside the listed mutators (`id[i, 0] = ...`, a mutating helper
#   without `!`, `tap { |s| s.replace(...) }`, a default that reassigns the id). Out of scope
#   because nobody builds a FHIR path by accident through these shapes; ordinary assignment, `<<`,
#   `concat` and `!` methods are caught.
# - A second adapter on another base URL built in class-factory form (a receiverless
#   `new(base_url: ...)` inside `def self.x` or `class << self`). Out of scope because pointing
#   the adapter at a second server from inside its own class is a design decision made in review.
# - Reopening FhirAdapter (or another generic namespace) from a file outside GENERIC_PATH is never
#   scanned. Out of scope because the check scans the generic path by file, and code that patches
#   the adapter from elsewhere is a deliberate cross-file change that review sees.
module FhirBoundary
  GENERIC_PATH = %w[
    lib/corvid/adapters/base.rb
    lib/corvid/adapters/fhir_adapter.rb
    lib/corvid/fhir_reference.rb
    lib/corvid/value_objects.rb
    lib/corvid/adapter_error.rb
    lib/corvid/adapters/ports.rb
    lib/corvid/adapters/ports/ehr.rb
    lib/corvid/adapters/ports/vault.rb
    lib/corvid/adapters/ports/clearinghouse.rb
    lib/corvid/adapters/ports/payments.rb
    lib/corvid/adapters/ports/budget.rb
    lib/corvid/adapters/unsupported_operation.rb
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

  BASE_CLASS = "Corvid::Adapters::Base"
  # The classes whose instance defs and constants are each defined once across the generic path.
  PINNED_OWNERS = [ ADAPTER_CLASS, BASE_CLASS ].freeze

  # The root list of the pinned plumbing: instance defs of the adapter that build, route or send
  # requests. PLUMBING_PATH records a fingerprint for each, for every adapter def they call
  # (transitively) and for every adapter or Base constant they read (see Inventory#pinned); a def
  # with one of these names anywhere else is a finding.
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

  PORT_PREFIX = "Corvid::Adapters::Ports"

  # The ports and the error they raise, defined by the rest of the generic path (a mixin may name only these).
  PORT_NAMESPACES = %w[
    Corvid::Adapters::Ports Corvid::Adapters::Ports::Ehr Corvid::Adapters::Ports::Vault
    Corvid::Adapters::Ports::Clearinghouse Corvid::Adapters::Ports::Payments Corvid::Adapters::Ports::Budget
    Corvid::Adapters::UnsupportedOperation
  ].freeze

  # The one `local::CONST` read the real tree makes, recorded by def: [qualified def, constant name].
  LOCAL_CONSTANT_READS = [
    [ "Corvid::Adapters::Ports.operations", "OPERATIONS" ], [ "Corvid::Adapters::Ports.port_for", "OPERATIONS" ]
  ].freeze

  # Instance variables of other generic-path classes: readable anywhere, written only in the one def.
  OWNED_IVARS = {
    :@claimed_ports => "Corvid::Adapters::Base.claims_ports",
    :@port => "Corvid::Adapters::UnsupportedOperation#initialize",
    :@operation => "Corvid::Adapters::UnsupportedOperation#initialize"
  }.freeze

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
  # Marks a forwarded parameter that has no fixed place at a call site (rest, post, block).
  UNBOUND = :*
  TRANSPORT_CONSTANTS = %w[Faraday HTTParty RestClient Excon Typhoeus HTTPX HTTP HTTPClient Socket
                           TCPSocket UDPSocket OpenURI Curl].freeze
  NET_REQUEST_CLASSES = %w[Get Post Put].freeze
  HTTP_VERBS = %i[get post put patch head options request request_get request_post request_put
                  request_head request_delete delete send_request start read].freeze
  PROCESS_CALLS = %i[system exec spawn fork syscall `].freeze
  # Verbs that are also requests when passed as a block symbol (`list.map(&:read)`).
  BLOCK_PASS_VERBS = (HTTP_VERBS + [ :open ]).freeze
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
                         corvid/value_objects corvid/fhir_reference corvid/adapter_error
                         corvid/adapters/ports corvid/adapters/ports/ehr corvid/adapters/ports/vault
                         corvid/adapters/ports/clearinghouse corvid/adapters/ports/payments
                         corvid/adapters/ports/budget corvid/adapters/unsupported_operation].freeze
  DYNAMIC_CALLS = %i[send public_send __send__ eval instance_eval class_eval module_eval instance_exec
                     define_method const_get const_set const_source_location constantize
                     safe_constantize method alias_method instance_method public_instance_method
                     public_method singleton_method bind bind_call to_proc instance_variable_set
                     instance_variable_get define_singleton_method class_exec module_exec remove_method
                     undef_method method_missing respond_to_missing? binding local_variable_set
                     local_variable_get try try! refine using delegate def_delegator def_delegators
                     instance_delegate].freeze
  MIXIN_CALLS = %i[include prepend extend].freeze
  VISIBILITY_CALLS = %i[public private protected module_function private_class_method
                        public_class_method].freeze
  # Calls that change a local's value in place, besides any method ending in `!`.
  MUTATING_CALLS = %i[<< concat insert prepend replace clear].freeze
  ATTR_CALLS = %i[attr attr_reader attr_writer attr_accessor].freeze
  # Lexer tokens that carry no meaning, dropped before a def is fingerprinted: comments, embedded
  # documents, line breaks inside an expression (IGNORED_NEWLINE) and the end marker. NEWLINE and
  # SEMICOLON are not ignored: they are the one statement separator (see STATEMENT_SEPARATORS).
  IGNORED_TOKENS = %i[COMMENT IGNORED_NEWLINE EMBDOC_BEGIN EMBDOC_LINE EMBDOC_END EOF
                      __END__].freeze
  # A newline and a `;` both separate statements (`return\n x` is not `return x`); a run of them is one.
  STATEMENT_SEPARATORS = %i[NEWLINE SEMICOLON].freeze
  # A separator right before one of these, or right after an OPENERS token, separates no statements
  # (Prism lexes a line break before a closer as NEWLINE), so it is dropped.
  CLOSERS = %i[PARENTHESIS_RIGHT BRACKET_RIGHT BRACE_RIGHT EMBEXPR_END KEYWORD_END COLON].freeze
  OPENERS = %i[PARENTHESIS_LEFT PARENTHESIS_LEFT_PARENTHESES BRACKET_LEFT BRACKET_LEFT_ARRAY BRACE_LEFT
               EMBEXPR_BEGIN LAMBDA_BEGIN KEYWORD_DO KEYWORD_DO_LOOP KEYWORD_BEGIN KEYWORD_THEN].freeze
  SEPARATOR_MARK = "\n"
  # Token types that share their value with another type only because of the whitespace (or context)
  # around them: `f (x)` and `f(x)`, `a -1` and `a - 1`, `f [1]` and `f[1]`, `f /x/` and `f / x`,
  # `x if y` and `if y then x end`. These are hashed as "TYPE:value" so the whitespace that changes
  # the meaning changes the fingerprint; every other token is hashed by its value alone.
  WHITESPACE_SENSITIVE_TOKENS = %i[
    PARENTHESIS_LEFT_PARENTHESES PARENTHESIS_LEFT_GROUPING BRACKET_LEFT_ARRAY LAMBDA_BEGIN BRACE_LEFT_HASH
    UMINUS UMINUS_NUM UPLUS USTAR USTAR_STAR UAMPERSAND UCOLON_COLON UDOT_DOT UDOT_DOT_DOT
    REGEXP_BEGIN SYMBOL_BEGIN KEYWORD_DO_LAMBDA KEYWORD_DO_LOOP
    KEYWORD_IF_MODIFIER KEYWORD_UNLESS_MODIFIER KEYWORD_WHILE_MODIFIER KEYWORD_UNTIL_MODIFIER
    KEYWORD_RESCUE_MODIFIER
  ].freeze

  OPERATION_MARK = /\$|%24/
  OPERATION_SUFFIX = %r{\A/\$(?:#{STANDARD_OPERATIONS.join('|')})\z}
  BANG_METHOD = /\w!\z/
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

  # Shapes of call arguments shared by the inventory and the scanner.
  module Syntax
    module_function

    def args(node)
      node.arguments&.arguments || []
    end

    def plain_receiver?(receiver)
      receiver.nil? || receiver.is_a?(Prism::SelfNode)
    end

    # The one expression of an `#{...}` part; nil for anything else.
    def embedded_node(part)
      return nil unless part.is_a?(Prism::EmbeddedStatementsNode)

      body = part.statements&.body
      body.first if body&.length == 1
    end

    # Where a parameter sits at a call site: its position, its keyword, or UNBOUND.
    def param_slots(parameters)
      return {} unless parameters

      slots = {}
      (parameters.requireds + parameters.optionals).each_with_index do |param, index|
        slots[param.name] = index if param.respond_to?(:name)
      end
      parameters.keywords.each { |param| slots[param.name] = param.name }
      (parameters.posts + [ parameters.rest, parameters.keyword_rest, parameters.block ]).each do |param|
        slots[param.name] = UNBOUND if param.respond_to?(:name) && param.name
      end
      slots
    end

    # The argument a call binds to a slot; nil when the call gives none.
    def bound_argument(call, slot)
      arguments = args(call)
      keywords = arguments.last.is_a?(Prism::KeywordHashNode) ? arguments.last.elements : []
      return arguments.reject { |arg| arg.is_a?(Prism::KeywordHashNode) }[slot] if slot.is_a?(Integer)

      pair = keywords.find { |element| element.is_a?(Prism::AssocNode) && symbol_key?(element.key, slot) }
      pair&.value
    end

    def symbol_key?(key, name)
      key.is_a?(Prism::SymbolNode) && key.unescaped == name.to_s
    end

    # The local names an argument reads directly or inside `#{...}` parts.
    def mentions(node)
      case node
      when Prism::LocalVariableReadNode then [ node.name ]
      when Prism::InterpolatedStringNode then node.parts.flat_map { |part| mentions(embedded_node(part)) }
      else []
      end
    end

    # A splat, double splat, block-pass or `...` hides which argument lands where.
    def hidden_arguments?(call)
      call.block.is_a?(Prism::BlockArgumentNode) || args(call).any? do |arg|
        arg.is_a?(Prism::SplatNode) || arg.is_a?(Prism::ForwardingArgumentsNode) ||
          (arg.is_a?(Prism::KeywordHashNode) && arg.elements.any?(Prism::AssocSplatNode))
      end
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

    # A call that changes a local in place counts as assigning it.
    def visit_call_node(node)
      receiver = node.receiver
      @assigned[receiver.name] << nil if receiver.is_a?(Prism::LocalVariableReadNode) && mutating?(node.name)
      super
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

    # Required positional and required keyword parameters.
    def self.required_names(parameters)
      return [] unless parameters

      (parameters.requireds + parameters.keywords.grep(Prism::RequiredKeywordParameterNode))
        .filter_map { |param| param.name if param.respond_to?(:name) }
    end

    private

    def mutating?(name)
      MUTATING_CALLS.include?(name) || name.match?(BANG_METHOD)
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

  # The constants a def body reads, as [segments, rooted], not descending into nested defs.
  class ConstantReads < Prism::Visitor
    include ConstPaths

    attr_reader :reads

    def initialize
      super()
      @reads = []
    end

    def visit_def_node(_node); end

    def visit_constant_read_node(node)
      @reads << [ [ node.name.to_s ], false ]
    end

    def visit_constant_path_node(node)
      path = const_path(node)
      path ? @reads << path : super
    end
  end

  # What the generic path files define, gathered before any rule runs: every class, module and
  # constant name, every constant write, and every instance def of the adapter and Base.
  class Inventory < Prism::Visitor
    include ConstPaths
    include Syntax

    DefRecord = Struct.new(:file, :owner, :name, :node, :calls, :reads, :scopes)
    WriteRecord = Struct.new(:file, :owner, :name, :node)

    attr_reader :names, :defs, :writes

    def initialize
      super()
      @names = Set.new
      @defs = []
      @writes = []
      @scopes = []
      @opaque = 0 # inside a singleton class, block or lambda: defs there are not instance defs
    end

    def add(file, program)
      @file = file
      @scopes = []
      visit(program)
    end

    def visit_class_node(node)
      define_scope(node) { super }
    end

    def visit_module_node(node)
      define_scope(node) { super }
    end

    %i[singleton_class block lambda].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        @opaque += 1
        super(node)
      ensure
        @opaque -= 1
      end
    end

    def visit_def_node(node)
      record_def(node) if node.receiver.nil? && @opaque.zero? && PINNED_OWNERS.include?(def_owner)
      super
    end

    %i[constant_write constant_or_write constant_and_write constant_operator_write
       constant_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        record_write(node, @scopes.last, node.name.to_s)
        super(node)
      end
    end

    %i[constant_path_write constant_path_or_write constant_path_and_write
       constant_path_operator_write constant_path_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        define_path(node, node.respond_to?(:target) ? node.target : node)
        super(node)
      end
    end

    # { call name => [ slot ] }: where the id goes at every call that ends in fhir_read/fhir_update,
    # grown until no instance def of the adapter adds another.
    def forwarders
      @forwarders ||= begin
        sinks = ID_WRAPPERS.transform_values(&:dup)
        loop do
          grown = grow(sinks)
          break grown if grown == sinks

          sinks = grown
        end
      end
    end

    # Defs after the first of the same name, per class (Base or the adapter), across all files.
    def repeated_defs
      @defs.group_by { |record| [ record.owner, record.name ] }.values.flat_map do |records|
        records.partition { |record| record.scopes.last.start_with?("#{PORT_PREFIX}::") }.flatten.drop(1)
      end
    end

    # Constant writes of the adapter or Base after the first of the same name.
    def repeated_writes
      pinned_writes.values.flatten.group_by { |write| [ write.owner, write.name ] }.values
                   .flat_map { |writes| writes.drop(1) }
    end

    # { name => [file, node] } of everything fingerprinted: PLUMBING, the adapter defs it calls
    # (transitively), and the adapter or Base constants any of them reads.
    def pinned
      defs = adapter_defs
      constants = pinned_writes
      pins = {}
      queue = PLUMBING.filter_map { |name| defs[name] }
      until queue.empty?
        record = queue.shift
        next if pins.key?(record.name)

        pins[record.name] = [ record.file, record.node ]
        queue.concat(called_defs(record, defs))
        read_constants(record, constants).each { |name, write| pins[name] ||= [ write.file, write.node ] }
      end
      pins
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

    def record_write(node, owner, name)
      @names << [ owner, name ].compact.join("::")
      @writes << WriteRecord.new(@file, owner, name, node)
    end

    # `Parent::NAME = ...` defines NAME only when Parent is already a defined name.
    def define_path(node, target)
      parent = target.parent && const_path(target.parent)
      segment = path_segment(target)
      return unless parent && segment

      owner = resolve(parent.first.join("::"), parent.last, @scopes, @names)
      record_write(node, owner, segment) if owner
    end

    # A port module's defs are Base's (it includes them): redefining one in Base is a repeat.
    def def_owner
      @scopes.last&.start_with?("#{PORT_PREFIX}::") ? BASE_CLASS : @scopes.last
    end

    def record_def(node)
      calls = BodyCalls.new.tap { |walker| walker.visit(node.body) }.calls
      reads = ConstantReads.new.tap { |walker| walker.visit(node.body) }.reads
      @defs << DefRecord.new(@file, def_owner, node.name.to_s, node, calls, reads, @scopes.dup)
    end

    def adapter_defs
      @defs.select { |record| record.file == ADAPTER_FILE && record.owner == ADAPTER_CLASS }
           .group_by(&:name).transform_values(&:first)
    end

    # { "Owner::NAME" => [ writes ] } for the constants of the adapter and Base.
    def pinned_writes
      @writes.select { |write| PINNED_OWNERS.include?(write.owner) }
             .group_by { |write| "#{write.owner}::#{write.name}" }
    end

    def called_defs(record, defs)
      record.calls.select { |call| plain_receiver?(call.receiver) }.filter_map { |call| defs[call.name.to_s] }
    end

    # [bare name, first write] of each adapter or Base constant a def reads, resolved lexically
    # and then through Base (the adapter's ancestor in the generic path).
    def read_constants(record, constants)
      record.reads.filter_map do |parts, rooted|
        name = parts.join("::")
        full = resolve(name, rooted, record.scopes, @names) || ("#{BASE_CLASS}::#{name}" unless rooted)
        write = constants[full]&.first
        [ write.name, write ] if write
      end
    end

    def grow(sinks)
      result = sinks.transform_values(&:dup)
      @defs.select { |record| record.owner == ADAPTER_CLASS }.each do |record|
        slots = forwarded_slots(record, sinks)
        (result[record.name.to_sym] ||= []).concat(slots) if slots.any?
      end
      result.transform_values(&:uniq)
    end

    # The slots of a def's own parameters that reach an id position inside it.
    def forwarded_slots(record, sinks)
      slots = param_slots(record.node.parameters)
      record.calls.flat_map do |call|
        (sinks[call.name] || []).flat_map { |slot| mentions(bound_argument(call, slot)).filter_map { |name| slots[name] } }
      end
    end
  end

  # --- the check -----------------------------------------------------------------------------

  def self.check(root:, files:, registry:, today:, plumbing: PLUMBING_PATH)
    errors = input_errors(files, today)
    return failure(errors, registry) if errors.any?

    parsed = files.to_h { |file| [ file, parse_file(root, file, errors) ] }.compact
    inventory = build_inventory(parsed, errors)
    scanners = scan_all(parsed, inventory, errors)
    findings = scanners.values.flat_map(&:findings) + repeat_findings(inventory) +
               plumbing_findings(root, plumbing, parsed, inventory, errors)
    entries = load_registry(root, registry, today, errors)
    remaining = apply_registry(entries, findings, errors, stale_check: errors.none? { |e| e.start_with?("source ") })
    Result.new(remaining, errors, build_message(remaining, errors, registry))
  rescue StandardError, SystemStackError => e
    failure([ "FHIR boundary check could not run (#{e.class})" ], registry)
  end

  # The names whose fingerprints the plumbing file must record for the tree under root.
  def self.pinned_names(root:)
    load_tree(root).last.pinned.keys
  end

  # { name => SHA256 of its tokens } for every pinned def and constant of the tree under root.
  def self.fingerprints(root:)
    parsed, inventory = load_tree(root)
    inventory.pinned.transform_values { |file, node| fingerprint(parsed.fetch(file).last, node) }
  end

  # [parsed files, inventory] of the generic path under root; raises when a file cannot be read.
  def self.load_tree(root)
    parsed = GENERIC_PATH.to_h { |file| [ file, parse_source(File.binread(File.join(root, file))) ] }
    [ parsed, Inventory.new.tap { |inventory| parsed.each { |file, (program, _)| inventory.add(file, program) } } ]
  end

  # SHA256 of a def's lexer tokens joined with one space. Each token counts by its value, except a
  # WHITESPACE_SENSITIVE_TOKENS type, which counts as "TYPE:value". Comments, whitespace and line
  # breaks that separate no statements are dropped; NEWLINE and SEMICOLON count as one statement
  # separator, a run of them is one, and one next to an opener or closer is dropped.
  def self.fingerprint(tokens, node)
    range = node.location.start_offset...node.location.end_offset
    kept = tokens.filter_map do |token, _state|
      next unless range.cover?(token.location.start_offset) && !IGNORED_TOKENS.include?(token.type)

      [ token_type(token), token_text(token) ]
    end
    Digest::SHA256.hexdigest(drop_formatting_separators(kept).map(&:last).join(" "))
  end

  def self.token_type(token)
    STATEMENT_SEPARATORS.include?(token.type) ? :SEPARATOR : token.type
  end

  def self.token_text(token)
    return SEPARATOR_MARK if STATEMENT_SEPARATORS.include?(token.type)

    WHITESPACE_SENSITIVE_TOKENS.include?(token.type) ? "#{token.type}:#{token.value}" : token.value
  end

  # Collapses runs of separators and drops those that follow an opener or precede a closer.
  def self.drop_formatting_separators(kept)
    out = []
    kept.each_with_index do |(type, text), index|
      if type == :SEPARATOR
        next if out.empty? || out.last.first == :SEPARATOR || OPENERS.include?(out.last.first)
        next if CLOSERS.include?(kept[index + 1..].find { |t, _| t != :SEPARATOR }&.first)
      end
      out << [ type, text ]
    end
    out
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

  # The names, constant writes and adapter defs of every file; a file that fails is an error naming it.
  def self.build_inventory(parsed, errors)
    Inventory.new.tap do |inventory|
      parsed.each { |file, (program, _tokens)| guarded(file, errors) { inventory.add(file, program) } }
    end
  end

  # One Scanner per file that scanned; a file that cannot be scanned is an error naming it.
  def self.scan_all(parsed, inventory, errors)
    parsed.to_h do |file, (program, _tokens)|
      [ file, guarded(file, errors) { Scanner.new(file, inventory).tap { |scanner| scanner.visit(program) } } ]
    end.compact
  end

  def self.guarded(file, errors)
    yield
  rescue StandardError, SystemStackError => e
    errors << "source #{file} could not be scanned (#{e.class})"
    nil
  end

  # --- pinned plumbing -----------------------------------------------------------------------

  # A :plumbing finding for every pinned def or constant whose fingerprint differs from the recorded one.
  def self.plumbing_findings(root, path, parsed, inventory, errors)
    return [] unless parsed.key?(ADAPTER_FILE)

    pins = inventory.pinned
    (PLUMBING - pins.keys).each { |name| errors << "pinned plumbing def #{name} is missing from #{ADAPTER_FILE}" }
    recorded = load_plumbing(root, path, pins.keys, errors)
    return [] unless recorded

    pins.filter_map do |name, (file, node)|
      next if recorded[name] == fingerprint(parsed.fetch(file).last, node)

      Finding.new(file, node.location.start_line, name, :plumbing,
                  "pinned #{name} differs from its recorded fingerprint (review the change, then regenerate #{path})")
    end
  end

  # A :plumbing finding for each later definition of an adapter or Base def or constant.
  def self.repeat_findings(inventory)
    defs = inventory.repeated_defs.map do |record|
      Finding.new(record.file, record.node.location.start_line, record.name, :plumbing,
                  "def #{record.name} is defined more than once in #{record.owner}")
    end
    defs + inventory.repeated_writes.map do |write|
      Finding.new(write.file, write.node.location.start_line, write.name, :plumbing,
                  "constant #{write.name} is written more than once in #{write.owner}")
    end
  end

  # { name => fingerprint } from the plumbing file; nil, with errors, when it is not usable.
  # Its keys must be exactly the pinned names of the tree.
  def self.load_plumbing(root, path, names, errors)
    loaded = load_yaml(root, path, "plumbing", errors)
    return nil unless loaded

    data = loaded.first
    recorded = data.is_a?(Hash) && data.keys == [ "plumbing" ] ? data["plumbing"] : nil
    unless recorded.is_a?(Hash) && recorded.all? { |name, sha| fingerprint_entry?(name, sha) }
      errors << "plumbing #{path}: must be a Hash with one key `plumbing` mapping names to SHA256 hex digests"
      return nil
    end
    problems = (recorded.keys - names).map { |name| "plumbing #{path}: unknown name `#{name}`" } +
               (names - recorded.keys).map { |name| "plumbing #{path}: no fingerprint for `#{name}`" }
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
  DefInfo = Struct.new(:name, :qualified, :params, :required, :assigned)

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
                    LocalBindings.required_names(node.parameters), bindings.assigned)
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

      # Protects the pinned plumbing: a def named like it elsewhere, or a def on a constant, could shadow it.
      def check_def(node, info)
        add(node, :dynamic_dispatch, "def method_missing") if node.name == :method_missing
        add(node, :plumbing, "singleton def on a constant") if constant_receiver?(node.receiver)
        return unless reserved_def?(info) && !adapter_instance_def?(info)

        add(node, :plumbing, "def #{info.name} is named like pinned plumbing but is not the adapter's own def")
      end

      def constant_receiver?(receiver)
        receiver.is_a?(Prism::ConstantReadNode) || receiver.is_a?(Prism::ConstantPathNode)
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
        return if name && (NAMESPACES + PORT_NAMESPACES).include?(name)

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
        check_block_pass_verb(node)
        check_process_call(node)
        check_net_http_call(node)
        add(node, :transport, "call to open") if node.name == :open
        add(node, :transport, "call to IO.popen") if node.name == :popen && constant_named?(node.receiver, "IO")
      end

      # Protects the transport: an HTTP verb on any receiver is a request, but for the adapter's one send.
      def check_http_verb(node)
        return unless HTTP_VERBS.include?(node.name)
        return if adapter_request_call?(node) || adapter_path_delete_call?(node)

        add(node, :transport, "call to #{node.name} (an HTTP verb on any receiver)")
      end

      # `client.get ||= 1` and the like call the verb as well.
      def check_verb_write(node, name)
        add(node, :transport, "write through #{name} (an HTTP verb on any receiver)") if HTTP_VERBS.include?(name)
      end

      # `list.map(&:read)` sends the verb to every element.
      def check_block_pass_verb(node)
        pass = node.block
        return unless pass.is_a?(Prism::BlockArgumentNode) && pass.expression.is_a?(Prism::SymbolNode)

        verb = pass.expression.unescaped.to_sym
        add(node, :transport, "&:#{verb} passes an HTTP verb as a block") if BLOCK_PASS_VERBS.include?(verb)
      end

      # Exactly `build_http(uri).request(request)` inside execute_http.
      def adapter_request_call?(node)
        inner = node.receiver
        node.name == :request && adapter_def?("execute_http") && single_local_arg?(node) &&
          inner.is_a?(Prism::CallNode) && inner.name == :build_http && inner.receiver.nil? && single_local_arg?(inner)
      end

      # Exactly `<local>.path.to_s.delete("/")` inside require_path_qualified_base_url!.
      def adapter_path_delete_call?(node)
        return false unless node.name == :delete && adapter_def?("require_path_qualified_base_url!") && node.block.nil?

        arg = args(node).first
        args(node).length == 1 && arg.is_a?(Prism::StringNode) && arg.unescaped == "/" &&
          path_to_s_on_local?(node.receiver)
      end

      def path_to_s_on_local?(node)
        return false unless bare_call?(node, :to_s)

        path = node.receiver
        bare_call?(path, :path) && local_read?(path.receiver)
      end

      # A call to `name` with a receiver, no arguments and no block.
      def bare_call?(node, name)
        node.is_a?(Prism::CallNode) && node.name == name && !node.receiver.nil? && args(node).empty? &&
          node.block.nil?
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

      # Protects the id: it goes into the request path, so it must be the caller's own parameter,
      # never built here. Checked at every call that puts an argument into an id position.
      def check_id_argument(node)
        slots = @forwarders[node.name]
        return unless slots

        if hidden_arguments?(node)
          return add(node, :endpoint, "#{node.name} is called with a splat, block or `...` (its id cannot be determined)")
        end

        slots.each do |slot|
          id = bound_argument(node, slot)
          next if id.nil? && slot != UNBOUND
          next if id_ok?(id)

          add(node, :endpoint, "#{node.name} id argument is not a required parameter or a plain `/$operation` suffix")
        end
      end

      # A required parameter, a recorded local, or an interpolation of one of them with at most
      # one standard operation after it.
      def id_ok?(id)
        case id
        when Prism::LocalVariableReadNode then id_local?(id)
        when Prism::InterpolatedStringNode then interpolated_id?(id.parts)
        else false
        end
      end

      def interpolated_id?(parts)
        id = embedded_node(parts.first)
        return false unless id.is_a?(Prism::LocalVariableReadNode) && id_local?(id)

        suffix = parts[1]
        parts.length == 1 || (parts.length == 2 && suffix.is_a?(Prism::StringNode) && suffix.unescaped.match?(OPERATION_SUFFIX))
      end

      def id_local?(local)
        required_parameter?(local.name) || recorded_id_local?(local.name)
      end

      # A required parameter of the enclosing def that it never assigns or changes in place.
      def required_parameter?(name)
        info = @defs.last
        !info.nil? && info.required.include?(name) && info.assigned[name].empty?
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
    end

    # Instance variables, globals and attribute macros.
    module State
      private

      # Protects the adapter's state: only the listed ivars exist, written in initialize, used as recorded.
      def check_ivar(node, write:)
        if OWNED_IVARS.key?(node.name)
          return unless write && @defs.last&.qualified != OWNED_IVARS[node.name]

          return add(node, :state, "#{node.name} written outside #{OWNED_IVARS[node.name]}")
        end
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

      # `headers = @default_headers` hands the adapter's state to a variable the check cannot follow.
      def check_ivar_copy(node)
        value = node.value
        return unless value.is_a?(Prism::InstanceVariableReadNode) && INSTANCE_VARIABLES.include?(value.name)
        return if initializing?

        add(node, :state, "#{value.name} is copied into a variable")
      end

      def check_hidden_state(node, label)
        add(node, :state, "#{label} #{node.name}")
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
        arg.is_a?(Prism::SymbolNode) &&
          (INSTANCE_VARIABLES + OWNED_IVARS.keys).include?(:"@#{arg.unescaped}")
      end
    end

    # Dispatch the check cannot follow, requires, and FHIR operation names.
    module Dispatch
      private

      def check_dispatch_call(node)
        name = node.name
        add(node, :dynamic_dispatch, "dynamic dispatch via #{name}") if DYNAMIC_CALLS.include?(name)
        add(node, :dynamic_dispatch, "#{name} with an argument") if MIXIN_CALLS.include?(name) && !plain_include?(node)
        add(node, :endpoint, "instance_variable_set can repoint @base_url") if name == :instance_variable_set
        add(node, :dynamic_dispatch, "#{name} with a String") if VISIBILITY_CALLS.include?(name) && string_argument?(node)
      end

      # `include` of generic-path modules, in a class or module body, is the port mixin; the rest stays a finding.
      def plain_include?(node)
        return args(node).empty? unless node.name == :include && node.receiver.nil? && @scopes.any? && @defs.empty?

        args(node).all? do |arg|
          path = const_path(arg)
          path && PORT_NAMESPACES.include?(resolve(path.first.join("::"), path.last, @scopes, @defined))
        end
      end

      def string_argument?(node)
        args(node).any? { |arg| arg.is_a?(Prism::StringNode) || arg.is_a?(Prism::InterpolatedStringNode) }
      end

      # Protects the base URL: a second adapter instance could be pointed at another one.
      def check_adapter_instantiation(node)
        return unless %i[new allocate].include?(node.name) && adapter_receiver?(node.receiver)

        add(node, :endpoint, "#{node.name} makes a second adapter, which can have another base URL")
      end

      def adapter_receiver?(receiver)
        return receiver.name == :class && receiver.receiver.is_a?(Prism::SelfNode) if receiver.is_a?(Prism::CallNode)

        path = receiver && const_path(receiver)
        !path.nil? && resolve(path.first.join("::"), path.last, @scopes, @defined) == ADAPTER_CLASS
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
    include Syntax
    include Rules::Structure
    include Rules::Constants
    include Rules::Transport
    include Rules::Sinks
    include Rules::Wrappers
    include Rules::State
    include Rules::Dispatch

    attr_reader :findings

    def initialize(file, inventory)
      super()
      @file = file
      @defined = inventory.names
      @forwarders = inventory.forwarders
      @owners = []
      @scopes = []
      @defs = []
      @findings = []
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
      return super if local_constant_read?(node)

      add(node, :constant, "dynamic constant path (cannot determine what it names)")
      super
    end

    def local_constant_read?(node)
      node.parent.is_a?(Prism::LocalVariableReadNode) &&
        LOCAL_CONSTANT_READS.include?([ @defs.last&.qualified, path_segment(node) ])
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
      check_adapter_instantiation(node)
      super
    end

    # --- state ---

    %i[instance_variable_read instance_variable_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_ivar(node, write: kind != :instance_variable_read)
        super(node)
      end
    end

    %i[global_variable_read global_variable_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_hidden_state(node, "global variable")
        super(node)
      end
    end

    %i[class_variable_read class_variable_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_hidden_state(node, "class variable")
        super(node)
      end
    end

    # Every way to assign: the value may not be the adapter's state, and globals and class variables are state.
    %i[local_variable instance_variable global_variable class_variable constant].product(
      %i[write or_write and_write operator_write]
    ).each do |scope, operator|
      define_method(:"visit_#{scope}_#{operator}_node") do |node|
        check_ivar_copy(node)
        check_ivar(node, write: true) if scope == :instance_variable
        check_hidden_state(node, scope.to_s.tr("_", " ")) if %i[global_variable class_variable].include?(scope)
        super(node)
      end
    end

    %i[index_or_write index_and_write index_operator_write index_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_ivar_receiver_write(node)
        super(node)
      end
    end

    %i[call_or_write call_and_write call_operator_write call_target].each do |kind|
      define_method(:"visit_#{kind}_node") do |node|
        check_ivar_receiver_write(node)
        check_verb_write(node, node.respond_to?(:read_name) ? node.read_name : node.name.to_s.chomp("=").to_sym)
        super(node)
      end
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
