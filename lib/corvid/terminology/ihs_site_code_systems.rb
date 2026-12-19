# frozen_string_literal: true

require "json"
require "set"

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
      BLANK = /\A[\p{White_Space}\p{Cf}]*\z/
      PADDED = /\A[\p{White_Space}\p{Cf}]|[\p{White_Space}\p{Cf}]\z/
      private_constant :DIRECTORY, :FILES, :SITE_CONTENT, :MAX_DEPTH, :JSON_SCALARS,
                       :TEXT_ENCODINGS, :BLANK, :PADDED

      LookupResult = IhsCodeSystems::LookupResult

      # True for a valid UTF-8 or US-ASCII String; only these are read as text.
      def self.text?(value)
        value.is_a?(String) && TEXT_ENCODINGS.include?(value.encoding) && value.valid_encoding?
      end

      # True for nil, or text made only of Unicode whitespace or format characters.
      def self.blank_code?(code)
        code.nil? || (text?(code) && BLANK.match?(code))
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
          LookupResult.new(system: url, code: code, reason: reason)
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
          refuse!("is not a Hash") unless resource.is_a?(Hash)

          assert_json_value!(resource, 0, Set.new)
          copy = deep_freeze(deep_copy(resource))
          assert_site_header!(copy)
          assert_site_concepts!(copy)
          copy
        end

        private

        def assert_json_value!(value, depth, seen)
          refuse!("nests deeper than #{MAX_DEPTH} levels") if depth > MAX_DEPTH

          case value
          when Hash, Array then assert_json_container!(value, depth, seen)
          when String then refuse!("has a string that is not valid UTF-8") unless text?(value)
          when Float then refuse!("has a non-finite number") unless value.finite?
          else refuse!("has a non-JSON value: #{value.class}") unless JSON_SCALARS.any? { |type| value.is_a?(type) }
          end
        end

        def assert_json_container!(container, depth, seen)
          refuse!("is self-referential") unless seen.add?(container.object_id)

          if container.is_a?(Hash)
            container.each_key { |key| refuse!("has a non-String key") unless key.is_a?(String) }
            container.each_key { |key| assert_json_value!(key, depth + 1, seen) }
            container.each_value { |nested| assert_json_value!(nested, depth + 1, seen) }
          else
            container.each { |nested| assert_json_value!(nested, depth + 1, seen) }
          end
        end

        def assert_site_header!(resource)
          refuse!("resourceType is not CodeSystem") unless resource["resourceType"] == "CodeSystem"
          refuse!("url is not a site url: #{resource['url'].inspect}") unless known_system?(resource["url"])
          refuse!("status is not active") unless resource["status"] == "active"
          refuse!("version is blank") unless present_text?(resource["version"])
          return if SITE_CONTENT.include?(resource["content"])

          refuse!("content is not complete or fragment: #{resource['content'].inspect}")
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
          refuse!("code is blank") unless present_text?(code)
          refuse!("code has surrounding whitespace: #{code.inspect}") if PADDED.match?(code)
          refuse!("display is blank: #{code}") unless present_text?(concept["display"])
          refuse!("concept is nested: #{code}") if concept.key?("concept")
          refuse!("concept has properties: #{code}") if concept.key?("property")
        end

        def assert_site_count!(resource, size)
          return unless resource.key?("count")
          return if resource["count"].is_a?(Integer) && resource["count"] == size

          refuse!("count is not #{size}: #{resource['count'].inspect}")
        end

        def refuse!(problem)
          raise ArgumentError, "site table #{problem}"
        end

        def present_text?(value)
          text?(value) && !BLANK.match?(value)
        end

        def assert_unregistered!(registry, code_system)
          registry.resolve(code_system.url, code_system.version)
        rescue ExpansionError
          nil
        else
          raise ArgumentError, "code system already registered: #{code_system.url}|#{code_system.version}"
        end

        def known_system?(system)
          system.is_a?(String) && FILES.key?(system)
        end

        def missed(system, code, reason)
          LookupResult.new(system: system, code: code, reason: reason)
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

        def deep_copy(value)
          case value
          when Hash then value.to_h { |key, nested| [ deep_copy(key), deep_copy(nested) ] }
          when Array then value.map { |nested| deep_copy(nested) }
          when String then value.dup
          else value
          end
        end
      end
    end
  end
end
