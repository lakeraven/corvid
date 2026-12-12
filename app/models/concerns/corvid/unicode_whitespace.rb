# frozen_string_literal: true

module Corvid
  # Leading and trailing characters in Ruby's /[[:space:]]/, the Unicode
  # White_Space set String#blank? uses. String#strip leaves NBSP, NEL, and
  # ideographic space. Writes use this so they satisfy the person_identifier
  # CHECK, and lookups use it so they find the value that was stored.
  module UnicodeWhitespace
    def self.strip_edges(text)
      text.gsub(/\A[[:space:]]+|[[:space:]]+\z/, "")
    end
  end
end
