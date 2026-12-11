# frozen_string_literal: true

module Corvid
  module PolicyTemplates
    # A quoted eCFR passage, or a placeholder a site still has to fill.
    # `text` and each CFR section are stored with leading and trailing
    # invisible characters removed (the same class as `blank_text?`). `digest`
    # is the SHA-256 hex of that stored text, or nil when `text` is nil.
    # Rendering uses the stored text with no second strip. `retrieved_on` is
    # an ISO date string; a YAML Date is stored as `iso8601`. A non-Hash entry
    # raises InvalidTemplateError and names the block key, not the value.
    class CitationBlock
      ISO_DATE = /\A\d{4}-\d{2}-\d{2}\z/

      attr_reader :key, :version, :status, :cfr_sections, :retrieved_on, :text, :note, :source, :digest

      def self.from_data(key:, data:, source:)
        unless data.is_a?(Hash)
          raise InvalidTemplateError, "citation block #{key} must be a mapping"
        end

        text = data["text"]
        text = text.is_a?(String) ? PolicyTemplates.strip_text(text) : nil
        note = data["note"]
        note = nil unless note.is_a?(String)
        new(
          key: key.to_s,
          version: PolicyTemplates.version!(data["version"], "citation block #{key} version"),
          status: data["status"].to_s,
          cfr_sections: normalize_sections(data["cfr_sections"]),
          retrieved_on: normalize_retrieved_on(data["retrieved_on"]),
          text: text,
          note: note,
          source: source.to_s
        )
      end

      def initialize(key:, version:, status:, cfr_sections:, retrieved_on:, text:, note:, source:)
        @key = PolicyTemplates.freeze_string(key)
        @version = version
        @status = PolicyTemplates.freeze_string(status)
        @cfr_sections = cfr_sections
        @retrieved_on = retrieved_on.nil? ? nil : PolicyTemplates.freeze_string(retrieved_on)
        @text = text.nil? ? nil : PolicyTemplates.freeze_string(text)
        @note = note.nil? ? nil : PolicyTemplates.freeze_string(note)
        @source = PolicyTemplates.freeze_string(source)
        @digest = @text.nil? ? nil : Digest::SHA256.hexdigest(@text).freeze
        freeze
      end

      # Filled only when every part a site must supply is present. Anything
      # missing, blank, or not a real calendar date stays a placeholder.
      def placeholder?
        return true unless status == "filled"
        return true unless text.is_a?(String) && !PolicyTemplates.blank_text?(text)
        return true unless sections_filled?
        return true unless retrieved_on_iso?

        false
      end

      class << self
        private

        def normalize_sections(value)
          return [].freeze unless value.is_a?(Array)

          value.map { |section|
            next section unless section.is_a?(String)

            PolicyTemplates.freeze_string(PolicyTemplates.strip_text(section))
          }.freeze
        end

        def normalize_retrieved_on(value)
          return value.iso8601 if value.instance_of?(Date)
          return value if value.is_a?(String)

          nil
        end
      end

      private

      def sections_filled?
        cfr_sections.is_a?(Array) &&
          !cfr_sections.empty? &&
          cfr_sections.all? { |section| section.is_a?(String) && !PolicyTemplates.blank_text?(section) }
      end

      def retrieved_on_iso?
        return false unless retrieved_on.is_a?(String)
        return false unless retrieved_on.match?(ISO_DATE)

        Date.iso8601(retrieved_on).iso8601 == retrieved_on
      rescue Date::Error
        false
      end
    end
  end
end
