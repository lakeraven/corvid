# frozen_string_literal: true

require "json"

module Corvid
  module Terminology
    # IHS service unit, community and health record category vocabularies,
    # published as definition-only FHIR R4 CodeSystems. IHS assigns the codes
    # and each site supplies its own table; Corvid ships none. Publishing a
    # vocabulary decides nothing about eligibility: a code that is missing, not
    # in a site table, or looked up with no table could not be determined, and
    # is never a "no".
    module IhsSiteCodeSystems
      SERVICE_UNIT_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-service-unit"
      COMMUNITY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-community"
      HEALTH_RECORD_CATEGORY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-health-record-category"

      DIRECTORY = File.expand_path("code_systems", __dir__)
      FILES = {
        SERVICE_UNIT_URL => "ihs-service-unit.json",
        COMMUNITY_URL => "ihs-community.json",
        HEALTH_RECORD_CATEGORY_URL => "ihs-health-record-category.json"
      }.freeze
      SITE_CONTENT = %w[complete fragment].freeze
      MAX_DEPTH = 100
      JSON_SCALARS = [ Integer, Float, String, TrueClass, FalseClass, NilClass ].freeze
      TEXT_ENCODINGS = [ Encoding::UTF_8, Encoding::US_ASCII ].freeze
      VISIBLE = /[[\p{L}\p{N}\p{P}\p{S}]&&[^\p{Default_Ignorable_Code_Point}\u2800\uFFFC\u{1D159}]]/
      CODE = /\A(?:#{VISIBLE}[[\p{M}]&&[^\p{Default_Ignorable_Code_Point}]]*)+\z/
      CONTROL = /\p{Cc}/
      # Bound once so a value cannot override how it is classified or walked.
      CLASS_OF = Kernel.instance_method(:class)
      STRING_ENCODING = String.instance_method(:encoding)
      STRING_VALID = String.instance_method(:valid_encoding?)
      HASH_EACH = Hash.instance_method(:each_pair)
      HASH_KEY = Hash.instance_method(:key?)
      HASH_IDENTITY = Hash.instance_method(:compare_by_identity?)
      ARRAY_EACH = Array.instance_method(:each)
      private_constant :DIRECTORY, :FILES, :SITE_CONTENT, :MAX_DEPTH, :JSON_SCALARS, :TEXT_ENCODINGS,
                       :VISIBLE, :CODE, :CONTROL, :CLASS_OF, :STRING_ENCODING, :STRING_VALID,
                       :HASH_EACH, :HASH_KEY, :HASH_IDENTITY, :ARRAY_EACH

      LookupResult = IhsCodeSystems::LookupResult

      # The real class of +value+, whatever +value+ defines.
      def self.class_of(value)
        CLASS_OF.bind_call(value)
      end

      # True for a valid UTF-8 or US-ASCII String (not a subclass); only these
      # are read as text.
      def self.text?(value)
        String.equal?(class_of(value)) && TEXT_ENCODINGS.include?(STRING_ENCODING.bind_call(value)) &&
          STRING_VALID.bind_call(value)
      end

      # True for nil, or text with no visible character.
      def self.blank_code?(code)
        NilClass === code || (text?(code) && !VISIBLE.match?(code))
      end

      # Why +value+ is not present text (NFC, no control character, at least
      # one visible character), or nil when it is.
      def self.text_problem(value)
        return "is not text" unless text?(value)
        return "is not NFC" unless value.unicode_normalized?(:nfc)
        return "has a control character" if CONTROL.match?(value)

        "has no visible character" unless VISIBLE.match?(value)
      end

      # Why +value+ is not a code (present text in which every character is
      # visible or a combining mark following one), or nil when it is.
      def self.code_problem(value)
        problem = text_problem(value)
        return problem if problem

        "has an invisible character" unless CODE.match?(value)
      end

      # +value+ as a LookupResult can hold it: anything outside Object (such
      # as a BasicObject) is recorded as nil, keeping the result's reason.
      def self.echo(value)
        value if Object === value
      end

      def self.present_text?(value)
        text_problem(value).nil?
      end

      def self.present_code?(value)
        code_problem(value).nil?
      end

      # A site-supplied table for one of the site URLs. A code not in the
      # table could not be determined, even when the table is complete.
      class SiteTable
        attr_reader :code_system

        # Builds a table from a validated, deep-frozen copy of +resource+.
        # Raises ArgumentError as IhsSiteCodeSystems.validated_copy does.
        def self.build(resource)
          new(IhsSiteCodeSystems.validated_copy(resource))
        end
        private_class_method :new

        def initialize(resource)
          @code_system = CodeSystem.from_fhir(resource)
          @displays = resource.fetch("concept").to_h { |concept| [ concept["code"], concept["display"] ] }.freeze
          freeze
        end

        def url
          code_system.url
        end

        def version
          code_system.version
        end

        def content
          code_system.content
        end

        def complete?
          code_system.complete?
        end

        def lookup(code)
          return missed(code, :missing_code) if IhsSiteCodeSystems.blank_code?(code)

          display = @displays[code] if IhsSiteCodeSystems.text?(code)
          return missed(code, :unknown_code) if display.nil?

          LookupResult.new(system: url, code: code, display: display)
        end

        private

        def missed(code, reason)
          LookupResult.new(system: url, code: IhsSiteCodeSystems.echo(code), reason: reason)
        end
      end

      class << self
        # Fresh copies of all three CodeSystem resources, service unit first.
        def resources
          FILES.keys.map { |url| resource(url) }
        end

        # A fresh copy of the resource for +url+ (exact match), else nil.
        def resource(url)
          return nil unless known_system?(url)

          deep_copy(parsed.fetch(url))
        end

        def code_systems
          resources.map { |resource| CodeSystem.from_fhir(resource) }
        end

        # Registers all three code systems in +registry+ and returns it.
        def register(registry)
          systems = code_systems
          systems.each { |code_system| assert_unregistered!(registry, code_system) }
          systems.each { |code_system| registry.register(code_system) }
          registry
        end

        # The shipped systems carry no codes, so a present code in a known
        # system is :concepts_not_present.
        def lookup(system, code)
          return missed(system, code, :unknown_system) unless known_system?(system)
          return missed(system, code, :missing_code) if blank_code?(code)

          missed(system, code, :concepts_not_present)
        end

        # Builds a SiteTable from a site-supplied CodeSystem resource. Raises
        # ArgumentError as validated_copy does.
        def site_table(resource)
          SiteTable.build(resource)
        end

        # A deep-frozen copy of a site-supplied CodeSystem resource. Raises
        # ArgumentError on anything that is not a JSON value tree holding a
        # flat, active, complete or fragment table for one of the site URLs.
        # The argument is never frozen or mutated.
        def validated_copy(resource)
          refuse!("is not a Hash") unless Hash.equal?(class_of(resource))

          assert_json_tree!(resource)
          copy = deep_freeze(deep_copy(resource))
          assert_json_tree!(copy)
          assert_site_header!(copy)
          assert_site_concepts!(copy)
          copy
        end

        private

        def assert_json_tree!(value)
          assert_json_value!(value, 0, {}.compare_by_identity)
        end

        # Only plain Hash and Array containers and exact scalar classes are
        # accepted. +ancestors+ holds the containers on the current path only,
        # so a container reused outside its own subtree is not a cycle.
        def assert_json_value!(value, depth, ancestors)
          refuse!("nests deeper than #{MAX_DEPTH} levels") if depth > MAX_DEPTH

          klass = class_of(value)
          if Hash.equal?(klass) || Array.equal?(klass)
            assert_json_container!(value, klass, depth, ancestors)
          else
            assert_json_scalar!(value, klass)
          end
        end

        def assert_json_container!(container, klass, depth, ancestors)
          refuse!("is self-referential") if ancestors.key?(container)

          ancestors[container] = true
          if Hash.equal?(klass)
            assert_json_hash!(container, depth, ancestors)
          else
            ARRAY_EACH.bind_call(container) { |nested| assert_json_value!(nested, depth + 1, ancestors) }
          end
          ancestors.delete(container)
        end

        def assert_json_hash!(hash, depth, ancestors)
          refuse!("has a compare_by_identity Hash") if HASH_IDENTITY.bind_call(hash)

          HASH_EACH.bind_call(hash) do |key, _nested|
            refuse!("has a non-String key") unless String.equal?(class_of(key))
            assert_json_value!(key, depth + 1, ancestors)
          end
          refuse!("has a modifierExtension") if HASH_KEY.bind_call(hash, "modifierExtension")
          HASH_EACH.bind_call(hash) { |_key, nested| assert_json_value!(nested, depth + 1, ancestors) }
        end

        def assert_json_scalar!(value, klass)
          refuse!("has a non-JSON value") unless JSON_SCALARS.any? { |type| type.equal?(klass) }
          refuse!("has a string that is not valid UTF-8") if String.equal?(klass) && !text?(value)
          refuse!("has a non-finite number") if Float.equal?(klass) && !value.finite?
        end

        def assert_site_header!(resource)
          refuse!("resourceType is not CodeSystem") unless resource["resourceType"] == "CodeSystem"
          refuse!("url is not a site url: #{resource['url'].inspect}") unless known_system?(resource["url"])
          refuse!("status is not active") unless resource["status"] == "active"
          version_problem = text_problem(resource["version"])
          refuse!("version #{version_problem}") if version_problem
          assert_site_flags!(resource)
          return if SITE_CONTENT.include?(resource["content"])

          refuse!("content is not complete or fragment: #{resource['content'].inspect}")
        end

        def assert_site_flags!(resource)
          if resource.key?("caseSensitive") && !resource["caseSensitive"].equal?(true)
            refuse!("caseSensitive is not true: #{resource['caseSensitive'].inspect}")
          end
          refuse!("supplements another code system") if resource.key?("supplements")
        end

        def assert_site_concepts!(resource)
          concepts = resource["concept"]
          refuse!("has no concepts") unless concepts.is_a?(Array) && !concepts.empty?

          concepts.each { |concept| assert_site_concept!(concept) }
          codes = concepts.map { |concept| concept["code"] }
          refuse!("has duplicate codes") unless codes.uniq.size == codes.size
          assert_site_count!(resource, concepts.size)
        end

        def assert_site_concept!(concept)
          refuse!("concept is not a Hash") unless concept.is_a?(Hash)

          code = concept["code"]
          code_problem = code_problem(code)
          refuse!("code #{code_problem}: #{code.inspect}") if code_problem
          display_problem = text_problem(concept["display"])
          refuse!("display #{display_problem}: #{code}") if display_problem
          refuse!("concept is nested: #{code}") if concept.key?("concept")
          refuse!("concept has properties: #{code}") if concept.key?("property")
        end

        def assert_site_count!(resource, size)
          return unless resource.key?("count")

          count = resource["count"]
          complete = resource["content"] == "complete"
          return if count.instance_of?(Integer) && (complete ? count == size : count >= size)

          refuse!("count is not #{complete ? '' : 'at least '}#{size}: #{count.inspect}")
        end

        def refuse!(problem)
          raise ArgumentError, "site table #{problem}"
        end

        def assert_unregistered!(registry, code_system)
          registry.resolve(code_system.url, code_system.version)
        rescue ExpansionError
          nil
        else
          raise ArgumentError, "code system already registered: #{code_system.url}|#{code_system.version}"
        end

        def known_system?(system)
          String === system && FILES.key?(system)
        end

        def missed(system, code, reason)
          LookupResult.new(system: echo(system), code: echo(code), reason: reason)
        end

        def parsed
          @parsed ||= FILES.transform_values do |filename|
            deep_freeze(JSON.parse(File.read(File.join(DIRECTORY, filename))))
          end.freeze
        end

        def deep_freeze(value)
          case value
          when Hash then value.each_value { |nested| deep_freeze(nested) }
          when Array then value.each { |nested| deep_freeze(nested) }
          end
          value.freeze
        end

        # Builds plain Hash, Array and String objects; +value+ has already been
        # walked, so it holds nothing else.
        def deep_copy(value)
          klass = class_of(value)
          if Hash.equal?(klass)
            {}.tap { |copy| HASH_EACH.bind_call(value) { |key, nested| copy[deep_copy(key)] = deep_copy(nested) } }
          elsif Array.equal?(klass)
            [].tap { |copy| ARRAY_EACH.bind_call(value) { |nested| copy << deep_copy(nested) } }
          elsif String.equal?(klass)
            String.new(value)
          else
            value
          end
        end
      end
    end
  end
end
