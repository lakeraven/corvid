# frozen_string_literal: true

module Corvid
  module PolicyTemplates
    # One version of a letter. `source` is "default" or "tenant_override".
    # `digest` is the SHA-256 hex of `body`.
    class Template
      attr_reader :key, :version, :body, :citation_block_key, :required_fields, :source, :digest

      def self.from_shipped(key, version, data)
        from_data(key: key, version: version, data: data, source: "default")
      end

      def self.from_override(key, data)
        unless data.is_a?(Hash)
          raise InvalidTemplateError, "template #{key} override must be a mapping"
        end

        version = PolicyTemplates.version!(data["version"], "template #{key} version")
        from_data(key: key, version: version, data: data, source: "tenant_override")
      end

      def initialize(key:, version:, body:, citation_block_key:, required_fields:, source:)
        @key = PolicyTemplates.freeze_string(key.to_s)
        @version = version
        @body = PolicyTemplates.freeze_string(body)
        @citation_block_key = PolicyTemplates.freeze_string(citation_block_key.to_s)
        @required_fields = required_fields.map { |field| PolicyTemplates.freeze_string(field) }.freeze
        @source = PolicyTemplates.freeze_string(source.to_s)
        @digest = Digest::SHA256.hexdigest(@body).freeze
        freeze
      end

      class << self
        private

        def from_data(key:, version:, data:, source:)
          unless data.is_a?(Hash)
            raise InvalidTemplateError, "template #{key} version #{version} must be a mapping"
          end

          body = data["body"]
          unless body.is_a?(String)
            raise InvalidTemplateError, "template #{key} version #{version} body must be a string"
          end

          fields = field_names(key, version, data["required_fields"])
          validate_tokens!(key, version, body, fields)
          new(
            key: key,
            version: version,
            body: body,
            citation_block_key: data["citation_block"].to_s,
            required_fields: fields,
            source: source
          )
        end

        def field_names(key, version, required_fields)
          unless required_fields.is_a?(Array)
            raise InvalidTemplateError, "template #{key} version #{version} required_fields must be a list"
          end

          required_fields.map { |field|
            unless field.is_a?(String)
              raise InvalidTemplateError, "template #{key} version #{version} required_fields must be strings"
            end

            field
          }
        end

        def validate_tokens!(key, version, body, fields)
          reject_malformed_tokens!(key, version, body)
          tokens = body.scan(TOKEN_RE).flatten
          if tokens.count("citation_block") != 1
            raise InvalidTemplateError,
              "template #{key} version #{version} must contain {{citation_block}} exactly once"
          end
          if fields.size != fields.uniq.size
            raise InvalidTemplateError, "template #{key} version #{version} required_fields must be unique"
          end

          body_fields = tokens.reject { |token| token == "citation_block" }
          return if body_fields.uniq.sort == fields.sort

          raise InvalidTemplateError,
            "template #{key} version #{version} required_fields do not match body tokens"
        end

        # Well-formed tokens are {{\w+}}. Any other {{ or }} is rejected.
        def reject_malformed_tokens!(key, version, body)
          remainder = body.gsub(TOKEN_RE, "")
          return unless remainder.include?("{{") || remainder.include?("}}")

          raise InvalidTemplateError,
            "template #{key} version #{version} contains a malformed placeholder"
        end
      end
    end
  end
end
