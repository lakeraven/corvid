# frozen_string_literal: true

module Corvid
  # Normalised form of an approver or submitter identifier for dual control.
  # Only a String can name an approver. Unicode whitespace and zero-width
  # characters are removed everywhere; a result that is empty, a non-String,
  # or a String that is not validly encoded normalises to nil (no approver).
  module ApproverIdentity
    BLANK_CHARACTERS = /[[:space:]\u200B\u200C\u200D\u2060\uFEFF]/

    module_function

    def normalize(value)
      return nil unless value.is_a?(String)
      return nil unless value.valid_encoding?

      normalized = value.encode(Encoding::UTF_8).gsub(BLANK_CHARACTERS, "")
      normalized.empty? ? nil : normalized
    rescue EncodingError
      nil
    end
  end
end
