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
      private_constant :DIRECTORY, :FILES, :SITE_CONTENT

      LookupResult = IhsCodeSystems::LookupResult

      # A site-supplied table for one of the site URLs. A code not in the
      # table could not be determined, even when the table is complete.
      class SiteTable
        attr_reader :code_system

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
          return missed(code, :missing_code) if missing?(code)

          display = @displays[code] if code.is_a?(String)
          return missed(code, :unknown_code) if display.nil?

          LookupResult.new(system: url, code: code, display: display)
        end

        private

        def missing?(code)
          code.nil? || (code.is_a?(String) && code.strip.empty?)
        end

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
          return missed(system, code, :missing_code) if missing?(code)

          missed(system, code, :concepts_not_present)
        end

        # Builds a SiteTable from a site-supplied CodeSystem resource. Raises
        # ArgumentError on anything that is not a flat, complete or fragment
        # table for one of the site URLs.
        def site_table(resource)
          raise ArgumentError, "site table is not a Hash" unless resource.is_a?(Hash)

          copy = deep_freeze(deep_copy(resource))
          assert_site_header!(copy)
          assert_site_concepts!(copy["concept"])
          SiteTable.new(copy)
        end

        private

        def assert_site_header!(resource)
          refuse!("resourceType is not CodeSystem") unless resource["resourceType"] == "CodeSystem"
          refuse!("url is not a site url: #{resource['url'].inspect}") unless known_system?(resource["url"])
          refuse!("version is blank") unless present_string?(resource["version"])
          return if SITE_CONTENT.include?(resource["content"])

          refuse!("content is not complete or fragment: #{resource['content'].inspect}")
        end

        def assert_site_concepts!(concepts)
          refuse!("has no concepts") unless concepts.is_a?(Array) && !concepts.empty?

          concepts.each { |concept| assert_site_concept!(concept) }
          codes = concepts.map { |concept| concept["code"] }
          refuse!("has duplicate codes") unless codes.uniq.size == codes.size
        end

        def assert_site_concept!(concept)
          refuse!("concept is not a Hash: #{concept.inspect}") unless concept.is_a?(Hash)
          refuse!("code is blank: #{concept['code'].inspect}") unless present_string?(concept["code"])
          refuse!("display is blank: #{concept['code']}") unless present_string?(concept["display"])
          refuse!("concept is nested: #{concept['code']}") if concept.key?("concept")
        end

        def refuse!(problem)
          raise ArgumentError, "site table #{problem}"
        end

        def present_string?(value)
          value.is_a?(String) && !value.strip.empty?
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

        def missing?(code)
          code.nil? || (code.is_a?(String) && code.strip.empty?)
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
