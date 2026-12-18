# frozen_string_literal: true

module Corvid
  module Api
    module V1
      # FHIR ConceptMap/$translate.
      #
      # One input channel per request. GET reads the raw query string.
      # POST reads a Parameters resource and is refused when the query
      # string also carries parameters. Only code, system, targetsystem,
      # url, and reverse are supported, and each name at most once.
      # reverse on GET accepts only the strings "true" and "false";
      # when the parameter is absent it is false. On POST, code is
      # valueCode or valueString, system, targetsystem, and url are
      # valueUri, and reverse is valueBoolean.
      #
      # Duplicates, a second channel, a body that is not Parameters, a
      # Parameters body with a top-level key other than resourceType,
      # parameter, id, meta, implicitRules, and language (such as a
      # top-level "url" or "targetsystem", which is never read as a
      # filter or as an absent filter), a known parameter whose value
      # is the wrong JSON type, and on GET
      # a supported parameter given as a bare key with no "=" (such as
      # "&url" or "&targetsystem", which the query parser yields as
      # nil) are missing input: the translator's fixed message. A bare
      # key is never read as an absent filter. An unsupported parameter
      # name is a separate fixed message that does not include the name
      # or the value. Both are HTTP 400 with a Parameters body (result
      # false, no matches). :missing_input from the translator is HTTP
      # 400. Every other outcome, including an unknown system and no
      # mapping, is HTTP 200.
      #
      # result is the first parameter. message is included only when
      # result is false. A match whose code is nil omits concept and
      # keeps equivalence and source.
      class ConceptMapTranslateController < BaseController
        FHIR_JSON = "application/fhir+json"

        INPUT_KEYS = {
          "code" => :code,
          "system" => :system,
          "targetsystem" => :target_system,
          "url" => :url,
          "reverse" => :reverse
        }.freeze

        CODE_VALUE_KEYS = %w[valueCode valueString].freeze

        # The only top-level keys a POST Parameters body may carry.
        BODY_KEYS = %w[resourceType parameter id meta implicitRules language].freeze

        REFUSAL_OUTCOMES = %i[missing_input unsupported_parameter].freeze

        UNSUPPORTED_PARAMETER_MESSAGE = "The translation request includes an unsupported parameter."

        Refusal = Data.define(:result, :outcome, :message, :matches)

        # The body's top-level keys are checked as sent; a wrapper key
        # added by ParamsWrapper would be mistaken for one of them.
        wrap_parameters false

        def translate
          outcome = translation
          render json: parameters_document(outcome),
                 content_type: FHIR_JSON,
                 status: http_status(outcome)
        end

        private

        def translation
          case refusal
          when :unsupported_parameter then unsupported_refusal
          when :missing_input then missing_input_refusal
          else Corvid::ConceptMapTranslation.translate(**extracted_inputs)
          end
        end

        def http_status(outcome)
          REFUSAL_OUTCOMES.include?(outcome.outcome) ? :bad_request : :ok
        end

        # The only place a request is classified as a refusal. Names
        # and the malformed flag are gathered first; this method
        # decides which fixed response, if any, they produce. On GET a
        # supported name whose parsed value is nil is a bare key, and
        # that is missing input.
        def refusal
          return @refusal if defined?(@refusal)

          names, malformed = submitted_parameters
          @refusal = if names.any? { |name| !INPUT_KEYS.key?(name) }
            :unsupported_parameter
          elsif malformed || names.uniq.size != names.size || bare_query_key?
            :missing_input
          end
        end

        # Rack::Utils.parse_query yields nil for a bare key ("url") and
        # "" for an empty value ("url="). Only nil is a bare key here;
        # an empty value is left for the translator to refuse.
        def bare_query_key?
          return false if request.post?

          parsed_query.any? { |name, value| INPUT_KEYS.key?(name) && value.nil? }
        end

        def submitted_parameters
          request.post? ? post_parameters : [ query_names, false ]
        end

        def post_parameters
          return [ [], true ] if query_names.any?

          entries = parameter_entries
          return [ [], entries == :malformed ] if entries.nil? || entries == :malformed

          [ entry_names(entries), entries.any? { |entry| !entry_acceptable?(entry) } ]
        end

        def query_names
          parsed_query.flat_map { |name, value| Array.new(value_count(value), name) }
        end

        def value_count(value)
          value.is_a?(Array) ? value.size : 1
        end

        def parsed_query
          Rack::Utils.parse_query(request.query_string)
        end

        def parameter_entries
          body = request.request_parameters
          return :malformed unless body.is_a?(Hash) && body["resourceType"] == "Parameters"
          return :malformed unless (body.keys.map(&:to_s) - BODY_KEYS).empty?

          entries = body["parameter"]
          return nil if entries.nil?
          return :malformed unless entries.is_a?(Array)

          entries
        end

        def entry_names(entries)
          entries.filter_map { |entry| parameter_name(entry) }
        end

        def parameter_name(entry)
          return unless entry.is_a?(Hash)

          name = entry["name"]
          name if name.instance_of?(::String)
        end

        def entry_acceptable?(entry)
          name = parameter_name(entry)
          return false if name.nil?
          return true unless INPUT_KEYS.key?(name)

          read_value(entry, INPUT_KEYS[name]) != :malformed
        end

        def unsupported_refusal
          Refusal.new(
            result: false,
            outcome: :unsupported_parameter,
            message: UNSUPPORTED_PARAMETER_MESSAGE,
            matches: []
          )
        end

        def missing_input_refusal
          Corvid::ConceptMapTranslation.translate(code: nil, system: nil)
        end

        def extracted_inputs
          request.post? ? body_inputs : query_inputs
        end

        def query_inputs
          parsed = parsed_query
          {
            code: parsed["code"],
            system: parsed["system"],
            target_system: parsed["targetsystem"],
            url: parsed["url"],
            reverse: query_reverse(parsed)
          }
        end

        # Only the strings "true" and "false". Anything else is passed
        # through so the translator reports missing input instead of
        # guessing a direction.
        def query_reverse(parsed)
          return false unless parsed.key?("reverse")

          case parsed["reverse"]
          when "true" then true
          when "false" then false
          else parsed["reverse"]
          end
        end

        def body_inputs
          entries = parameter_entries
          return empty_inputs if entries.nil?

          read_entries(entries)
        end

        def empty_inputs
          { code: nil, system: nil, target_system: nil, url: nil, reverse: false }
        end

        def read_entries(entries)
          inputs = empty_inputs
          entries.each do |entry|
            key = INPUT_KEYS[entry["name"]]
            inputs[key] = read_value(entry, key)
          end
          inputs
        end

        def read_value(entry, input_key)
          case input_key
          when :code then read_code(entry)
          when :reverse then read_reverse(entry)
          else read_uri(entry)
          end
        end

        def read_code(entry)
          keys = value_keys(entry)
          return :malformed unless keys.size == 1 && CODE_VALUE_KEYS.include?(keys.first)

          string_value(entry[keys.first])
        end

        def read_uri(entry)
          return :malformed unless value_keys(entry) == [ "valueUri" ]

          string_value(entry["valueUri"])
        end

        def read_reverse(entry)
          return :malformed unless value_keys(entry) == [ "valueBoolean" ]

          value = entry["valueBoolean"]
          value.equal?(true) || value.equal?(false) ? value : :malformed
        end

        def string_value(value)
          value.instance_of?(::String) ? value : :malformed
        end

        def value_keys(entry)
          entry.keys.map(&:to_s).select { |key| key.start_with?("value") }
        end

        def parameters_document(translation)
          {
            resourceType: "Parameters",
            parameter: parameter_list(translation)
          }
        end

        def parameter_list(translation)
          list = [ { name: "result", valueBoolean: translation.result } ]
          list << { name: "message", valueString: translation.message } unless translation.result
          translation.matches.each { |match| list << match_parameter(match) }
          list
        end

        def match_parameter(match)
          {
            name: "match",
            part: match_parts(match)
          }
        end

        def match_parts(match)
          parts = [ { name: "equivalence", valueCode: match.equivalence } ]
          parts << { name: "concept", valueCoding: coding_for(match) } unless match.code.nil?
          parts << { name: "source", valueUri: match.source }
          parts
        end

        def coding_for(match)
          coding = { system: match.system }
          coding[:code] = match.code unless match.code.nil?
          coding[:display] = match.display unless match.display.nil?
          coding
        end
      end
    end
  end
end
