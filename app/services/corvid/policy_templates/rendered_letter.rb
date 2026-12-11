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
    end
  end
end
