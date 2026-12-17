# frozen_string_literal: true

module Corvid
  module Api
    module V1
      # POST /corvid/api/v1/ValueSet/$expand
      #
      # Body is a FHIR Parameters resource. Uses the host's terminology
      # registry; nothing is loaded at boot.
      class ValueSetsController < BaseController
        NOT_FOUND = %i[unknown_code_system unknown_code_system_version unknown_value_set unknown_code].freeze
        NOT_SUPPORTED = %i[unsupported_filter unsupported_compose].freeze
        TYPED = {
          "valueSet" => [ "resource", :hash ],
          "url" => [ "valueUri", :string ],
          "filter" => [ "valueString", :string ],
          "count" => [ "valueInteger", :integer ],
          "offset" => [ "valueInteger", :integer ],
          "activeOnly" => [ "valueBoolean", :boolean ],
          "includeDesignations" => [ "valueBoolean", :boolean ]
        }.freeze

        rescue_from ActionController::BadRequest, with: :render_invalid_body

        def process_action(*)
          raw = request.raw_post.to_s.dup.force_encoding(Encoding::UTF_8)
          unless raw.valid_encoding?
            render_invalid_body(nil)
            return
          end

          super
        rescue ActionController::BadRequest
          render_invalid_body(nil)
        end

        def expand
          reject_query_parameters!
          args = expansion_keyword_args
          value_set = args.delete(:value_set)
          render json: expander.expand(value_set, **args)
        rescue Terminology::ExpansionError => error
          render json: outcome_body(error), status: outcome_status(error)
        end

        private

        def expander
          Terminology::Expander.new(registry: Corvid.configuration.terminology_registry)
        end

        # Query-string parameters are not part of the Parameters body. Any of
        # them is invalid_parameter, named, before the body is read.
        def reject_query_parameters!
          parameters = request.query_parameters
          return if parameters.empty?

          fail_parameter!(parameters.keys.first.to_s)
        end

        def expansion_keyword_args
          values = parameter_values
          assert_value_set_source!(values)
          {
            value_set: values["valueSet"],
            url: values["url"],
            filter: values["filter"],
            count: values["count"],
            offset: values.fetch("offset", 0),
            active_only: values.fetch("activeOnly", false),
            include_designations: values.fetch("includeDesignations", false)
          }
        end

        def parameter_values
          seen = {}
          parameter_list(parameters_body).each_with_object({}) do |param, values|
            name, value = typed_parameter(param)
            fail_parameter!(name) if seen[name]
            seen[name] = true
            values[name] = value
          end
        end

        def parameters_body
          parsed = JSON.parse(utf8_raw_post)
          return parsed if parameters_document?(parsed)

          fail_parameter!("resourceType")
        rescue JSON::ParserError
          fail_parameter!("body")
        end

        def utf8_raw_post
          raw = request.raw_post.to_s.dup.force_encoding(Encoding::UTF_8)
          fail_parameter!("body") unless raw.valid_encoding?
          raw
        end

        def parameters_document?(parsed)
          parsed.is_a?(Hash) && parsed["resourceType"] == "Parameters"
        end

        def assert_value_set_source!(values)
          has_value_set = values.key?("valueSet")
          has_url = values.key?("url")
          fail_parameter!("valueSet or url") unless has_value_set || has_url
          fail_parameter!("valueSet and url") if has_value_set && has_url
        end

        def parameter_list(body)
          list = body.fetch("parameter", [])
          fail_parameter!("parameter") unless list.is_a?(Array)
          list
        end

        def typed_parameter(param)
          fail_parameter!("parameter") unless param.is_a?(Hash)

          name = required_name(param)
          key, kind = TYPED[name]
          assert_parameter_type!(param, name, key, kind)
          [ name, param[key] ]
        end

        def required_name(param)
          name = param["name"]
          fail_parameter!("name") unless name.is_a?(String)
          fail_parameter!(name) unless TYPED.key?(name)
          name
        end

        def assert_parameter_type!(param, name, key, kind)
          fail_parameter!(name) unless value_carriers(param) == [ key ]
          fail_parameter!(name) unless value_kind?(param[key], kind)
        end

        def value_carriers(param)
          param.keys.select { |candidate| value_carrier?(candidate) }
        end

        def value_carrier?(key)
          text = key.to_s
          text == "resource" || text.start_with?("value")
        end

        def value_kind?(value, kind)
          case kind
          when :hash then value.is_a?(Hash)
          when :string then value.is_a?(String)
          when :integer then value.is_a?(Integer)
          when :boolean then value == true || value == false
          else false
          end
        end

        def fail_parameter!(detail)
          raise Terminology::ExpansionError.new(:invalid_parameter, detail)
        end

        def render_invalid_body(_exception)
          error = Terminology::ExpansionError.new(:invalid_parameter, "body")
          render json: outcome_body(error), status: :bad_request
        end

        def outcome_body(error)
          {
            "resourceType" => "OperationOutcome",
            "issue" => [
              {
                "severity" => "error",
                "code" => issue_code(error.reason),
                "diagnostics" => error.reason.to_s,
                "details" => { "text" => error.message }
              }
            ]
          }
        end

        def issue_code(reason)
          return "not-found" if NOT_FOUND.include?(reason)
          return "too-costly" if reason == :too_costly
          return "not-supported" if NOT_SUPPORTED.include?(reason)
          return "incomplete" if reason == :incomplete_code_system

          "invalid"
        end

        def outcome_status(error)
          error.reason == :invalid_parameter ? :bad_request : :unprocessable_entity
        end
      end
    end
  end
end
