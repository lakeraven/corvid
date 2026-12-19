# frozen_string_literal: true

module Corvid
  module PolicyTemplates
    # The rendered letter and the audit record a host persists with it.
    # `audit` names template and citation versions. It does not carry field values.
    class RenderedLetter
      attr_reader :text, :audit

      def initialize(text:, audit:)
        @text = text.freeze
        @audit = audit.freeze
        freeze
      end

      # Names the template and citation only. Letter text and field values stay out.
      def to_s
        format(
          "#<%s template_key=%s template_version=%s citation_block_key=%s>",
          self.class.name,
          audit["template_key"],
          audit["template_version"],
          audit["citation_block_key"]
        )
      end

      def inspect
        to_s
      end

      # Audit only. The host reads `text` explicitly when it sends the letter.
      def as_json(*)
        { "audit" => audit }
      end

      def to_json(*)
        as_json(*).to_json(*)
      end

      # Audit only, as a plain Hash. `to_yaml` does not include the letter text.
      def encode_with(coder)
        coder["audit"] = audit
      end
    end
  end
end
