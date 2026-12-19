# frozen_string_literal: true

require "json"

module Corvid
  module Terminology
    # IHS service eligibility and Classification (Beneficiary) vocabularies,
    # published as FHIR R4 CodeSystems. Publishing a vocabulary decides nothing
    # about eligibility: a code that is missing or not in a table could not be
    # determined, and is never a "no".
    module IhsCodeSystems
      ELIGIBILITY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-service-eligibility"
      BENEFICIARY_URL = "https://lakeraven.com/fhir/CodeSystem/ihs-beneficiary-classification"

      DIRECTORY = File.expand_path("code_systems", __dir__)
      FILES = {
        ELIGIBILITY_URL => "ihs-service-eligibility.json",
        BENEFICIARY_URL => "ihs-beneficiary-classification.json"
      }.freeze
      private_constant :DIRECTORY, :FILES

      # The outcome of one lookup. Not found is "could not determine", never "no".
      class LookupResult
        attr_reader :system, :code, :display, :reason

        def initialize(system:, code:, display: nil, reason: nil)
          @system = frozen_copy(system)
          @code = frozen_copy(code)
          @display = frozen_copy(display)
          @reason = reason
          freeze
        end

        # Found only with no reason and a real display; anything else could not be determined.
        def found?
          reason.nil? && display.is_a?(String) && !display.strip.empty?
        end

        def determination
          found? ? :found : :could_not_determine
        end

        private

        def frozen_copy(value)
          value.is_a?(String) ? value.dup.freeze : value
        end
      end

      class << self
        # Fresh copies of both CodeSystem resources, eligibility first.
        def resources
          FILES.keys.map { |url| resource(url) }
        end

        # A fresh copy of the resource for +url+ (exact match), else nil.
        def resource(url)
          return nil unless url.is_a?(String) && FILES.key?(url)

          deep_copy(parsed.fetch(url))
        end

        def code_systems
          resources.map { |resource| CodeSystem.from_fhir(resource) }
        end

        # Registers both code systems in +registry+ and returns it.
        def register(registry)
          systems = code_systems
          systems.each { |code_system| assert_unregistered!(registry, code_system) }
          systems.each { |code_system| registry.register(code_system) }
          registry
        end

        def lookup(system, code)
          return missed(system, code, :unknown_system) unless known_system?(system)
          return missed(system, code, :missing_code) if missing?(code)

          display = displays.fetch(system)[code] if code.is_a?(String)
          return missed(system, code, :unknown_code) if display.nil?

          LookupResult.new(system: system, code: code, display: display)
        end

        private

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

        def displays
          @displays ||= parsed.transform_values do |resource|
            resource.fetch("concept").to_h { |concept| [ concept["code"], concept["display"] ] }.freeze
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
          when Hash then value.transform_values { |nested| deep_copy(nested) }
          when Array then value.map { |nested| deep_copy(nested) }
          else value
          end
        end
      end
    end
  end
end
