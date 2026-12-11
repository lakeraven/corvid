# frozen_string_literal: true

module Corvid
  module PolicyTemplates
    # Fail closed, in order: tenant, template key, citation placeholder, fields.
    # TenantContext is never read. Substitution is a single gsub pass.
    class Renderer
      def initialize(library:)
        @library = library
      end

      def render(key, tenant:, fields:, rendered_at:)
        require_tenant!(tenant)
        template = resolve_template(tenant, key)
        citation = resolve_citation(tenant, template.citation_block_key)
        refuse_placeholder!(template, citation)
        RenderedLetter.new(
          text: substitute(template.body, citation, format_fields(template.required_fields, fields)),
          audit: audit_record(tenant, template, citation, rendered_at)
        )
      end

      private

      def require_tenant!(tenant)
        raise MissingTenantContextError, "tenant is required" if tenant.to_s.strip.empty?
      end

      def resolve_template(tenant, key)
        name = key.to_s
        unless @library.template_keys.include?(name)
          raise UnknownTemplateError, "unknown template #{name}"
        end

        override = lookup_override(tenant, "templates", name)
        return Template.from_override(name, override) if override

        @library.template(name)
      end

      def resolve_citation(tenant, key)
        override = lookup_override(tenant, "citation_blocks", key)
        if override
          return CitationBlock.from_data(key: key, data: override, source: "tenant_override")
        end

        @library.citation_block(key)
      end

      def lookup_override(tenant, bucket, key)
        entry = Corvid.configuration.policy_template_overrides[tenant.to_s]
        return nil unless entry.is_a?(Hash)

        bucket_data = entry[bucket]
        return nil unless bucket_data.is_a?(Hash)

        bucket_data[key]
      end

      def refuse_placeholder!(template, citation)
        return unless citation.placeholder?

        raise UnfilledPlaceholderError,
          "template #{template.key} citation block #{citation.key} is a placeholder; a site must fill it"
      end

      def format_fields(required, fields)
        keyed = stringify_fields(fields)
        unknown = keyed.keys - required
        raise ArgumentError, "unknown fields: #{unknown.sort.join(', ')}" if unknown.any?

        missing = required.select { |name| blank_field?(keyed[name]) }
        raise MissingFieldError, "missing required fields: #{missing.join(', ')}" if missing.any?

        required.to_h { |name| [ name, format_field(name, keyed[name]) ] }
      end

      def stringify_fields(fields)
        raise ArgumentError, "fields must be a Hash" unless fields.is_a?(Hash)

        fields.to_h { |key, value| [ key.to_s, value ] }
      end

      def blank_field?(value)
        value.nil? || (value.is_a?(String) && value.strip.empty?)
      end

      def format_field(name, value)
        return value if value.is_a?(String)
        return value.strftime("%Y-%m-%d") if value.instance_of?(Date)

        raise ArgumentError, "field #{name} must be a String or Date"
      end

      # One pass. A substituted value is not scanned again, so a value that
      # contains {{citation_block}} is copied literally.
      def substitute(body, citation, values)
        citation_text = render_citation(citation)
        body.gsub(TOKEN_RE) {
          token = Regexp.last_match(1)
          token == "citation_block" ? citation_text : values.fetch(token)
        }
      end

      def render_citation(citation)
        sections = citation.cfr_sections.join("\n")
        "#{sections}\n\n#{citation.text.strip}\nSource: eCFR, retrieved #{citation.retrieved_on}"
      end

      def audit_record(tenant, template, citation, rendered_at)
        {
          "tenant" => tenant.to_s,
          "template_key" => template.key,
          "template_version" => template.version,
          "template_source" => template.source,
          "template_digest" => template.digest,
          "citation_block_key" => citation.key,
          "citation_block_version" => citation.version,
          "citation_block_source" => citation.source,
          "citation_block_digest" => citation.digest,
          "cfr_sections" => citation.cfr_sections.dup.freeze,
          "rendered_at" => rendered_at.utc.iso8601
        }.freeze
      end
    end
  end
end
