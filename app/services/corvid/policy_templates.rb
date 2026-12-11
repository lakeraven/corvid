# frozen_string_literal: true

require "digest"

module Corvid
  # Site-configurable PRC policy letters. Citation wording is a person's
  # decision: the shipped block is a placeholder, and a letter refuses to
  # render until a site fills it. Field values can identify a patient, so
  # error messages and the audit record name keys only.
  module PolicyTemplates
    TOKEN_RE = /\{\{(\w+)\}\}/
    # Unicode whitespace, plus zero-width characters ActiveSupport#blank? misses.
    BLANK_TEXT_RE = /\A[[:space:]\u200B\u200C\u200D\u2060\uFEFF]*\z/
    STRIP_TEXT_RE = /\A[[:space:]\u200B\u200C\u200D\u2060\uFEFF]+|[[:space:]\u200B\u200C\u200D\u2060\uFEFF]+\z/
    VERSION_RE = /\A[1-9]\d*\z/

    class Error < StandardError; end
    class UnknownTemplateError < Error; end
    class UnknownCitationBlockError < Error; end
    class InvalidTemplateError < Error; end
    class UnfilledPlaceholderError < Error; end
    class MissingFieldError < Error; end

    def self.render(key, tenant:, fields:, library: Library.default, rendered_at: Time.current)
      Renderer.new(library: library).render(key, tenant:, fields:, rendered_at:)
    end

    # An Integer >= 1, or a String matching VERSION_RE (stored as that Integer).
    # "1_0", " 7 ", "1.0", 0, true, floats, and nil are InvalidTemplateError.
    def self.version!(value, label)
      number = integer_version(value, label)
      raise InvalidTemplateError, "#{label} must be >= 1" if number < 1

      number
    end

    # Nil, or a String of only Unicode whitespace and zero-width characters.
    def self.blank_text?(value)
      value.nil? || (value.is_a?(String) && BLANK_TEXT_RE.match?(value))
    end

    # Drops leading and trailing characters from the same class as blank_text?.
    def self.strip_text(value)
      value.gsub(STRIP_TEXT_RE, "")
    end

    def self.freeze_string(value)
      value.frozen? ? value : value.dup.freeze
    end

    def self.integer_version(value, label)
      case value
      when Integer
        value
      when String
        parse_version_string(value, label)
      else
        raise InvalidTemplateError, "#{label} is not an integer"
      end
    end

    def self.parse_version_string(value, label)
      raise InvalidTemplateError, "#{label} is not an integer" unless value.match?(VERSION_RE)

      Integer(value, 10)
    rescue ArgumentError
      raise InvalidTemplateError, "#{label} is not an integer"
    end
    private_class_method :integer_version, :parse_version_string
  end
end
