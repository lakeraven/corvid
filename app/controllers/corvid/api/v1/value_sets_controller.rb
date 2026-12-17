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
        VALUE_KEYS = %w[resource valueUri valueString valueInteger valueBoolean valueCode valueDecimal].freeze

        def expand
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

        def expansion_keyword_args
          values = parameter_values
          fail_parameter!("valueSet or url") unless values.key?("valueSet") || values.key?("url")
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
          body = parameters_body
          parameter_list(body).each_with_object({}) do |param, values|
            name, value = typed_parameter(param)
            values[name] = value unless name.nil?
          end
        end

        def parameters_body
          parsed = JSON.parse(request.raw_post.to_s)
          return parsed if parsed.is_a?(Hash) && parsed["resourceType"] == "Parameters"

          fail_parameter!("resourceType")
        rescue JSON::ParserError
          fail_parameter!("body")
        end

        def parameter_list(body)
          list = body.fetch("parameter", [])
          fail_parameter!("parameter") unless list.is_a?(Array)
          list
        end

        def typed_parameter(param)
          fail_parameter!("parameter") unless param.is_a?(Hash)

          name = param["name"].to_s
          spec = TYPED[name]
          return [ nil, nil ] if spec.nil?

          key, kind = spec
          assert_parameter_type!(param, name, key, kind)
          [ name, param[key] ]
        end

        def assert_parameter_type!(param, name, key, kind)
          present = VALUE_KEYS.select { |candidate| param.key?(candidate) }
          return if present == [ key ] && value_kind?(param[key], kind)

          fail_parameter!(name)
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

          "invalid"
        end

        def outcome_status(error)
          error.reason == :invalid_parameter ? :bad_request : :unprocessable_entity
        end
      end
    end
  end
end
