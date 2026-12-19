# frozen_string_literal: true

module Corvid
  # Reads one stored document and returns field values. This slice is the
  # interface only: nothing here calls a network or an extraction service.
  # Callers vault each value before a candidate row is stored (ADR 0003).
  module DocumentExtractor
    class Base
      def extract(document_token:, document_kind:)
        raise NotImplementedError, "extract is not implemented (#{document_kind.class}/#{document_token.class})"
      end
    end

    # One extracted field. `value` is the text the caller must vault; it is
    # not written to a corvid table, and inspect leaves it out so a log line
    # or an error report never carries document text. Keyword init, and a
    # single Hash of the same keys is accepted too.
    Field = Struct.new(
      :field,
      :value,
      :page,
      :span_start,
      :span_end,
      :confidence,
      :extractor_version,
      keyword_init: true
    ) do
      def inspect
        "#<#{self.class.name} field=#{field.inspect} page=#{page.inspect} extractor_version=#{extractor_version.inspect}>"
      end
      alias_method :to_s, :inspect

      def pretty_print(printer)
        printer.text(inspect)
      end

      # JSON keeps the value out too; read #value directly to vault it.
      def as_json(*)
        { "field" => field, "page" => page, "span_start" => span_start, "span_end" => span_end,
          "confidence" => confidence, "extractor_version" => extractor_version }
      end

      def to_json(*args)
        as_json.to_json(*args)
      end
    end
  end
end
