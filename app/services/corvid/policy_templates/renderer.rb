# frozen_string_literal: true

module Corvid
  module PolicyTemplates
    # Fail closed, in order: tenant (String or Symbol, then not blank),
    # template key (unknown key first; then override shape, unshipped
    # template keys, and an invalid override), citation placeholder, fields
    # (a string line break, then blank, then String or Date), then
    # rendered_at. TenantContext is never read. Substitution is one gsub pass.
    class Renderer
      OVERRIDE_BUCKETS = %w[templates citation_blocks].freeze
      RENDERED_AT_CLASSES = [ Time, DateTime, ActiveSupport::TimeWithZone ].freeze

      def initialize(library:)
        @library = library
      end

      def render(key, tenant:, fields:, rendered_at:)
        require_tenant!(tenant)
        template = resolve_template(tenant, key)
        citation = resolve_citation(tenant, template.citation_block_key)
        refuse_placeholder!(template, citation)
        values = format_fields(template.required_fields, fields)
        require_rendered_at!(rendered_at)
        RenderedLetter.new(
          text: substitute(template.body, citation, values),
          audit: audit_record(tenant, template, citation, rendered_at)
        )
      end

      private

      def require_tenant!(tenant)
        return if tenant_present?(tenant)

        raise MissingTenantContextError, "tenant is required"
      end

      # Type first, so a non-String/Symbol never reaches to_s or later checks.
      def tenant_present?(tenant)
        (tenant.is_a?(String) || tenant.is_a?(Symbol)) && !PolicyTemplates.blank_text?(tenant.to_s)
      end

      def require_rendered_at!(rendered_at)
        return if RENDERED_AT_CLASSES.any? { |klass| rendered_at.is_a?(klass) }

        raise ArgumentError, "rendered_at must be a Time, DateTime, or ActiveSupport::TimeWithZone"
      end

      def resolve_template(tenant, key)
        name = key.to_s
        unless @library.template_keys.include?(name)
          raise UnknownTemplateError, "unknown template #{name}"
        end

        reject_unshipped_template_overrides!(tenant)
        found, override = fetch_override(tenant, "templates", name)
        return Template.from_override(name, override) if found

        @library.template(name)
      end

      # Any templates-bucket key outside the library fails the render. The
      # shipped body is not used. Names keys only.
      def reject_unshipped_template_overrides!(tenant)
        templates = template_overrides_for(tenant)
        return if templates.nil?

        shipped = @library.template_keys
        unknown = templates.keys.map(&:to_s).reject { |key| shipped.include?(key) }.sort
        return if unknown.empty?

        raise InvalidTemplateError,
          "template override key #{unknown.join(", ")} is not a shipped template"
      end

      def template_overrides_for(tenant)
        entry = tenant_overrides(tenant)
        return nil if entry.nil? || !entry.key?("templates")

        entry["templates"]
      end

      def resolve_citation(tenant, key)
        found, override = fetch_override(tenant, "citation_blocks", key)
        if found
          return CitationBlock.from_data(key: key, data: override, source: "tenant_override")
        end

        @library.citation_block(key)
      end

      # [present, value]. A missing tenant entry, bucket, or key is not present.
      # A present citation value that is not a Hash is returned as-is;
      # CitationBlock.from_data raises InvalidTemplateError.
      def fetch_override(tenant, bucket, key)
        entry = tenant_overrides(tenant)
        return [ false, nil ] if entry.nil? || !entry.key?(bucket)
        return [ false, nil ] unless entry[bucket].key?(key)

        [ true, entry[bucket][key] ]
      end

      def tenant_overrides(tenant)
        entry = Corvid.configuration.policy_template_overrides[tenant.to_s]
        return nil if entry.nil?

        validate_tenant_override!(entry)
        entry
      end

      def validate_tenant_override!(entry)
        raise InvalidTemplateError, "tenant override must be a mapping" unless entry.is_a?(Hash)

        reject_unknown_override_keys!(entry)
        reject_non_hash_override_buckets!(entry)
      end

      def reject_unknown_override_keys!(entry)
        unknown = (entry.keys - OVERRIDE_BUCKETS).sort
        return if unknown.empty?

        raise InvalidTemplateError, "tenant override key #{unknown.join(", ")} is not allowed"
      end

      def reject_non_hash_override_buckets!(entry)
        OVERRIDE_BUCKETS.each do |bucket|
          next unless entry.key?(bucket)
          next if entry[bucket].is_a?(Hash)

          raise InvalidTemplateError, "tenant override #{bucket} must be a mapping"
        end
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

        reject_multiline_fields!(required, keyed)
        missing = required.select { |name| blank_field?(keyed[name]) }
        raise MissingFieldError, "missing required fields: #{missing.join(', ')}" if missing.any?

        required.to_h { |name| [ name, format_field(name, keyed[name]) ] }
      end

      # A string field with any line break (\R) names the field, never the value.
      # strip_text validates encoding. It also drops a break at either end, so
      # the match is against the original string.
      def reject_multiline_fields!(required, keyed)
        required.each do |name|
          value = keyed[name]
          next unless value.is_a?(String)

          PolicyTemplates.strip_text(value)
          raise ArgumentError, "field #{name} must be a single line" if value.match?(/\R/)
        end
      end

      def stringify_fields(fields)
        raise ArgumentError, "fields must be a Hash" unless fields.is_a?(Hash)

        fields.to_h { |key, value| [ key.to_s, value ] }
      end

      def blank_field?(value)
        PolicyTemplates.blank_text?(value)
      end

      def format_field(name, value)
        return value if value.is_a?(String)
        return value.strftime("%Y-%m-%d") if value.instance_of?(Date)

        raise ArgumentError, "field #{name} must be a String or Date"
      end

      # One pass. A substituted value is not scanned again, so a value that
      # contains {{citation_block}} is copied literally. Field values are
      # inserted verbatim, with no HTML escaping.
      def substitute(body, citation, values)
        citation_text = render_citation(citation)
        body.gsub(TOKEN_RE) {
          token = Regexp.last_match(1)
          token == "citation_block" ? citation_text : values.fetch(token)
        }
      end

      def render_citation(citation)
        sections = citation.cfr_sections.join("\n")
        "#{sections}\n\n#{citation.text}\nSource: eCFR, retrieved #{citation.retrieved_on}"
      end

      def audit_record(tenant, template, citation, rendered_at)
        {
          "tenant" => tenant.to_s.dup.freeze,
          "template_key" => template.key.dup.freeze,
          "template_version" => template.version,
          "template_source" => template.source.dup.freeze,
          "template_digest" => template.digest.dup.freeze,
          "citation_block_key" => citation.key.dup.freeze,
          "citation_block_version" => citation.version,
          "citation_block_source" => citation.source.dup.freeze,
          "citation_block_digest" => citation.digest.dup.freeze,
          "citation_block_retrieved_on" => citation.retrieved_on.dup.freeze,
          "cfr_sections" => frozen_strings(citation.cfr_sections),
          "rendered_at" => audit_timestamp(rendered_at)
        }.freeze
      end

      def frozen_strings(values)
        values.map { |value| value.dup.freeze }.freeze
      end

      # getutc and new_offset do not mutate the caller's object. Time#utc does.
      def audit_timestamp(rendered_at)
        iso8601_utc(rendered_at).dup.freeze
      end

      def iso8601_utc(rendered_at)
        return datetime_utc_iso8601(rendered_at) if rendered_at.is_a?(DateTime)

        rendered_at.getutc.iso8601
      end

      def datetime_utc_iso8601(rendered_at)
        rendered_at.new_offset(0).iso8601.sub(/\+00:00\z/, "Z")
      end
    end
  end
end
