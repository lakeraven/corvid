# frozen_string_literal: true

require "corvid/terminology/fhir_translate_client"

module Corvid
  module Terminology
    # Port for translating a code from one code system into another.
    #
    # #translate validates the request and hands it to an adapter, by default
    # FhirTranslateClient. The answer is an immutable Result: :matched,
    # :no_match, or :could_not_determine with a +reason+.
    class Translator
      # +target+ and +equivalence+ are set only for one distinct target code;
      # +equivalence+ stays nil when that code carries several equivalences.
      Result = Data.define(:status, :target, :equivalence, :matches, :reason) do
        def initialize(status:, target: nil, equivalence: nil, matches: [], reason: nil)
          frozen = matches.map { |match| match.transform_values { |value| value.dup.freeze }.freeze }
          super(status: status, target: target, equivalence: equivalence,
            matches: frozen.freeze, reason: reason)
        end

        # Build from validated usable matches, collapsing exact duplicates.
        def self.from_matches(matches)
          matches = matches.uniq
          return new(status: :no_match) if matches.empty?

          result = new(status: :matched, matches: matches)
          codes = result.matches.map { |match| match[:code] }.uniq
          return result unless codes.one?

          equivalence = result.matches.first[:equivalence] if result.matches.one?
          new(status: :matched, target: codes.first, equivalence: equivalence, matches: result.matches)
        end

        def self.undetermined(reason)
          new(status: :could_not_determine, reason: reason)
        end

        def matched? = status == :matched
        def no_match? = status == :no_match
        def could_not_determine? = status == :could_not_determine
      end

      # A non-blank, validly encoded String.
      def self.present_string?(value)
        value.is_a?(String) && value.valid_encoding? && !value.strip.empty?
      end

      def initialize(adapter: FhirTranslateClient.new)
        @adapter = adapter
      end

      def translate(code:, system:, target_system:, reverse: false)
        valid = [ code, system, target_system ].all? { |value| self.class.present_string?(value) }
        unless valid && (reverse.equal?(true) || reverse.equal?(false))
          return Result.undetermined(:invalid_request)
        end

        @adapter.translate(code: code, system: system, target_system: target_system, reverse: reverse)
      end
    end
  end
end
