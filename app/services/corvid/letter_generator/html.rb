# frozen_string_literal: true

module Corvid
  class LetterGenerator
    # Renders letter text as a minimal HTML document. The whole text is
    # escaped first, so a field value can never add markup. Blank lines
    # separate paragraphs; a single line break becomes <br>. The title is
    # generic and never carries PHI.
    module Html
      module_function

      def document(text, title:)
        <<~HTML
          <!DOCTYPE html>
          <html><head><meta charset="utf-8"><title>#{ERB::Util.html_escape(title)}</title></head>
          <body>
          #{paragraphs(text)}
          </body></html>
        HTML
      end

      def paragraphs(text)
        escaped = ERB::Util.html_escape(text.gsub(/\r\n?/, "\n")).to_str
        escaped.split(/\n[ \t]*\n+/)
          .map(&:strip)
          .reject(&:empty?)
          .map { |paragraph| "<p>#{paragraph.split("\n").map(&:strip).join("<br>\n")}</p>" }
          .join("\n")
      end
    end
  end
end
