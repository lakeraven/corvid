# frozen_string_literal: true

module Corvid
  module Api
    module V1
      # FHIR ConceptMap/$translate.
      #
      # GET reads query parameters. reverse accepts only the strings
      # "true" and "false"; when the parameter is absent it is false.
      # POST reads a Parameters resource: code (valueCode or valueString),
      # system (valueUri), targetsystem (valueUri), url (valueUri), and
      # reverse (valueBoolean). A body that is not Parameters, or a
      # known parameter whose value is the wrong JSON type, is missing
      # input.
      #
      # The response is a Parameters resource. result is first. message
      # is included only when result is false. :missing_input is HTTP 400.
      # Every other outcome, including an unknown system and no mapping,
      # is HTTP 200.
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

        def translate
          outcome = translation
          render json: parameters_document(outcome),
                 content_type: FHIR_JSON,
                 status: (outcome.outcome == :missing_input ? :bad_request : :ok)
        end

        private

        def translation
          inputs = extracted_inputs
          if inputs == :malformed
            Corvid::ConceptMapTranslation.translate(code: nil, system: nil)
          else
            Corvid::ConceptMapTranslation.translate(**inputs)
          end
        end

        def extracted_inputs
          request.post? ? body_inputs : query_inputs
        end

        def query_inputs
          {
            code: params[:code],
            system: params[:system],
            target_system: query_optional(:targetsystem),
            url: query_optional(:url),
            reverse: query_reverse
          }
        end

        def query_optional(key)
          params.key?(key) ? params[key] : nil
        end

        # Only the strings "true" and "false". Anything else is passed
        # through so the translator reports missing input instead of
        # guessing a direction.
        def query_reverse
          return false unless params.key?(:reverse)

          case params[:reverse]
          when "true" then true
          when "false" then false
          else params[:reverse]
          end
        end

        def body_inputs
          body = params.to_unsafe_h
          return :malformed unless body["resourceType"] == "Parameters"

          entries = body["parameter"]
          return empty_inputs if entries.nil?
          return :malformed unless entries.is_a?(Array)

          read_entries(entries)
        end

        def empty_inputs
          { code: nil, system: nil, target_system: nil, url: nil, reverse: false }
        end

        def read_entries(entries)
          inputs = empty_inputs
          entries.each do |entry|
            return :malformed unless entry.is_a?(Hash)
            next if INPUT_KEYS[entry["name"]].nil?

            value = read_value(entry, INPUT_KEYS[entry["name"]])
            return :malformed if value == :malformed

            inputs[INPUT_KEYS[entry["name"]]] = value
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
            part: [
              { name: "equivalence", valueCode: match.equivalence },
              { name: "concept", valueCoding: coding_for(match) },
              { name: "source", valueUri: match.source }
            ]
          }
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
