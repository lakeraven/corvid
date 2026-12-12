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

  FINDING_KINDS = %i[resource_type operation transport request_sink endpoint require dynamic_dispatch].freeze

  FHIR_WRAPPERS = %i[fhir_read fhir_search fhir_create fhir_update references_from_search
                     list_search_resources clinical_search validated_search].freeze
  TRANSPORT_DEFS = %w[execute_http build_http].freeze
  TRANSPORT_CONSTANTS = %w[Faraday HTTParty RestClient Excon Typhoeus HTTPX HTTP HTTPClient Socket
                           TCPSocket UDPSocket OpenURI Curl].freeze
  PROCESS_CALLS = %i[system exec spawn].freeze
  REQUEST_SINKS = %i[http_get http_post http_put execute_http collect_search_pages fetch_bundle_page].freeze
  PLUMBING_DEFS = %w[fhir_read fhir_search collect_search_pages fetch_bundle_page fhir_create fhir_update
                     http_get http_post http_put].freeze
  REQUIRE_ALLOWLIST = %w[net/http json uri ipaddr date time bigdecimal openssl zlib corvid/adapters/base
                         corvid/value_objects corvid/fhir_reference corvid/adapter_error].freeze
  DYNAMIC_CALLS = %i[send public_send __send__ eval instance_eval class_eval module_eval instance_exec
                     define_method const_get method].freeze

  OPERATION_TOKEN = %r{(?:\A|/)\$([A-Za-z][A-Za-z0-9-]*)}
  ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/
  ENTRY_KEYS = %w[location kind justification sunset].freeze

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

  def self.check(root:, files:, registry:, today:)
    errors = []
    findings = files.flat_map { |file| scan_file(root, file, errors) }
    entries = load_registry(root, registry, today, errors)
    remaining = apply_registry(entries, findings, errors, stale_check: errors.none? { |e| e.start_with?("source ") })
    Result.new(remaining, errors, build_message(remaining, errors, registry))
  end

  def self.scan_file(root, file, errors)
    source = File.binread(File.join(root, file))
    parsed = Prism.parse(source)
    if parsed.errors.any?
      first = parsed.errors.first
      errors << "source #{file} does not parse (line #{first.location.start_line}: #{first.message})"
      return []
    end
    Scanner.new(file).tap { |scanner| scanner.visit(parsed.value) }.findings
  rescue SystemCallError, IOError => e
    errors << "source #{file} is missing or unreadable (#{e.class})"
    []
  end

  # Returns the valid, unexpired entries as [location, kind] pairs; appends every problem to errors.
  def self.load_registry(root, registry, today, errors)
    data = YAML.safe_load(File.read(File.join(root, registry)), permitted_classes: [ Date ])
    unless data.is_a?(Hash) && data["exceptions"].is_a?(Array)
      errors << "registry #{registry}: top level must be a Hash whose `exceptions` key is an Array"
      return []
    end
    data["exceptions"].each_with_index.filter_map { |entry, index| validate_entry(entry, index, today, errors) }
  rescue StandardError, SyntaxError => e
    errors << "registry #{registry} cannot be loaded (#{e.class}: #{e.message.lines.first&.strip})"
    []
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

  # Walks one file's AST, tracking the enclosing `def` ("(top)" outside any).
  class Scanner < Prism::Visitor
    attr_reader :findings

    def initialize(file)
      super()
      @file = file
      @defs = []
      @findings = []
    end

    def visit_def_node(node)
      @defs.push(node.name.to_s)
      super
    ensure
      @defs.pop
    end

    def visit_call_node(node)
      check_call(node)
      super
    end

    def visit_constant_read_node(node)
      report_constant(node, node.name.to_s)
      super
    end

    def visit_constant_path_node(node)
      name = path_name(node)
      return super unless transport_constant?(name)

      report_constant(node, name)
      nil # reported once: do not descend into Net::HTTP's own parts
    end

    def visit_x_string_node(node)
      transport(node, "shell command")
      super
    end

    def visit_interpolated_x_string_node(node)
      transport(node, "shell command")
      super
    end

    def visit_string_node(node)
      node.unescaped.scan(OPERATION_TOKEN).flatten.each do |name|
        add(node, :operation, "non-standard FHIR operation $#{name}") unless STANDARD_OPERATIONS.include?(name)
      end
      super
    end

    private

    def current_def
      @defs.last || "(top)"
    end

    def add(node, kind, detail)
      finding = Finding.new(@file, node.location.start_line, current_def, kind, detail)
      @findings << finding unless @findings.include?(finding)
    end

    def check_call(node)
      check_resource_type(node)
      check_transport_call(node)
      check_request_sink(node)
      check_require(node)
      add(node, :dynamic_dispatch, "dynamic dispatch via #{node.name}") if DYNAMIC_CALLS.include?(node.name)
    end

    def args(node)
      node.arguments&.arguments || []
    end

    # --- resource_type ---

    def check_resource_type(node)
      return unless FHIR_WRAPPERS.include?(node.name)

      first = args(node).first
      if first.is_a?(Prism::StringNode)
        return if R4_RESOURCE_TYPES.include?(first.unescaped)

        add(node, :resource_type, "#{first.unescaped.inspect} is not a FHIR R4 resource type")
      elsif !FHIR_WRAPPERS.map(&:to_s).include?(current_def)
        add(node, :resource_type, "#{node.name} resource type is not a string literal (cannot be determined)")
      end
    end

    # --- transport ---

    def transport(node, detail)
      add(node, :transport, detail) unless TRANSPORT_DEFS.include?(current_def)
    end

    def path_name(node)
      node.full_name.delete_prefix("::")
    rescue Prism::ConstantPathNode::DynamicPartsInConstantPathError,
           Prism::ConstantPathNode::MissingNodesInConstantPathError
      ""
    end

    def transport_constant?(name)
      name == "Net::HTTP" || name.start_with?("Net::HTTP::") || TRANSPORT_CONSTANTS.include?(name)
    end

    def report_constant(node, name)
      transport(node, "reference to #{name}") if TRANSPORT_CONSTANTS.include?(name)
      transport(node, "reference to #{name}") if node.is_a?(Prism::ConstantPathNode) && transport_constant?(name)
    end

    def check_transport_call(node)
      name = node.name
      if node.receiver.nil? || kernel?(node.receiver)
        transport(node, "call to #{name}") if PROCESS_CALLS.include?(name) || (name == :open && node.receiver.nil?)
        transport(node, "call to Kernel.open") if name == :open && node.receiver
      elsif constant?(node.receiver, "URI") && name == :open
        transport(node, "call to URI.open")
      elsif constant?(node.receiver, "IO") && name == :popen
        transport(node, "call to IO.popen")
      end
    end

    def kernel?(receiver)
      constant?(receiver, "Kernel")
    end

    def constant?(node, name)
      node.is_a?(Prism::ConstantReadNode) && node.name.to_s == name
    end

    # --- request sinks and endpoints ---

    def check_request_sink(node)
      return unless REQUEST_SINKS.include?(node.name) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode))

      unless PLUMBING_DEFS.include?(current_def)
        add(node, :request_sink, "#{node.name} called outside the adapter's request plumbing")
      end
      url = args(node)[node.name == :execute_http ? 1 : 0] # execute_http(method, url, body)
      add(node, :endpoint, "#{node.name} endpoint is not a base_url-relative FHIR R4 path") unless stock_endpoint?(url)
    end

    def stock_endpoint?(url)
      return true if url.is_a?(Prism::LocalVariableReadNode)
      return false unless url.is_a?(Prism::InterpolatedStringNode)

      base, path, next_part = url.parts
      base_url_part?(base) && path.is_a?(Prism::StringNode) && stock_path?(path.unescaped, next_part)
    end

    def base_url_part?(part)
      return false unless part.is_a?(Prism::EmbeddedStatementsNode)

      body = part.statements&.body
      body&.length == 1 && body.first.is_a?(Prism::InstanceVariableReadNode) && body.first.name == :@base_url
    end

    def stock_path?(path, next_part)
      return false unless path.start_with?("/")
      return resource_type_part?(next_part) if path == "/"

      path.match?(%r{\A/(?:#{R4_RESOURCE_TYPES.join('|')})(?:[/?]|\z)})
    end

    def resource_type_part?(part)
      return false unless part.is_a?(Prism::EmbeddedStatementsNode)

      body = part.statements&.body
      body&.length == 1 && body.first.is_a?(Prism::LocalVariableReadNode) && body.first.name == :resource_type
    end

    # --- require ---

    def check_require(node)
      return unless node.receiver.nil? && %i[require require_relative].include?(node.name)

      first = args(node).first
      if !first.is_a?(Prism::StringNode)
        add(node, :require, "#{node.name} with a non-literal argument")
      elsif !REQUIRE_ALLOWLIST.include?(first.unescaped)
        add(node, :require, "#{node.name} #{first.unescaped.inspect} is not on the allowlist")
      end
    end
  end
end
