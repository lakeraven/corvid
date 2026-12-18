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
          @system = system
          @code = code
          @display = display
          @reason = reason
        end

        def found?
          reason.nil?
        end

        def determination
          found? ? :found : :could_not_determine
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
          code_systems.each { |code_system| registry.register(code_system) }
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
