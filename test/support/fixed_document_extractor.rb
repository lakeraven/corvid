# frozen_string_literal: true

# Deterministic extractor double for document extraction review specs (corvid#398).
class FixedDocumentExtractor < Corvid::DocumentExtractor::Base
  attr_reader :calls

  def initialize(fields)
    @fields = Array(fields)
    @calls = []
  end

  def extract(document_token:, document_kind:)
    @calls << { document_token: document_token, document_kind: document_kind }
    @fields
  end
end
