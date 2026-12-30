# frozen_string_literal: true

module Corvid
  class LetterGenerator
    # A generated letter. `content` is the letter and carries PHI; every
    # other representation (to_s, inspect, as_json, to_json, to_yaml) names
    # type, recipient, format and the template audit only.
    class Letter
      attr_reader :type, :recipient, :format, :content_type, :content, :audit

      def initialize(type:, recipient:, format:, content_type:, content:, audit:)
        @type = type
        @recipient = recipient
        @format = format
        @content_type = PolicyTemplates.freeze_string(content_type)
        @content = PolicyTemplates.freeze_string(content)
        @audit = audit.frozen? ? audit : audit.dup.freeze
        freeze
      end

      def to_s
        Kernel.format(
          "#<%s type=%s recipient=%s format=%s template_key=%s>",
          self.class.name, type, recipient, self.format, audit["template_key"]
        )
      end

      def inspect
        to_s
      end

      # No content. The host reads `content` explicitly when it sends the letter.
      def as_json(*)
        { "type" => type.to_s, "recipient" => recipient.to_s, "format" => self.format.to_s, "audit" => audit }
      end

      def to_json(*)
        as_json(*).to_json(*)
      end

      # `to_yaml` does not include the letter content.
      def encode_with(coder)
        as_json.each { |key, value| coder[key] = value }
      end
    end
  end
end
