# frozen_string_literal: true

require "digest"

module Corvid
  # Site-configurable PRC policy letters. Citation wording is a person's
  # decision: the shipped block is a placeholder, and a letter refuses to
  # render until a site fills it. Field values can identify a patient, so
  # error messages and the audit record name keys only.
  module PolicyTemplates
    TOKEN_RE = /\{\{(\w+)\}\}/
    # No visible character. Onigmo here accepts \p{Default_Ignorable_Code_Point}
    # (Unicode 17); \p{Di} is the same property. The five fillers are not all in
    # that set: U+2800 braille blank, U+3164, U+115F, U+1160, U+FFA0.
    INVISIBLE_TEXT = /[\p{Z}\p{C}[:space:]\p{Default_Ignorable_Code_Point}\u2800\u3164\u115F\u1160\uFFA0]/
    BLANK_TEXT_RE = /\A#{INVISIBLE_TEXT}*\z/
    STRIP_TEXT_RE = /\A#{INVISIBLE_TEXT}+|#{INVISIBLE_TEXT}+\z/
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

    # Nil, or a String with no visible character (empty string included).
    def self.blank_text?(value)
      return true if value.nil?
      return false unless value.is_a?(String)

      BLANK_TEXT_RE.match?(utf8_text!(value))
    end

    # Drops leading and trailing characters from the same class as blank_text?.
    def self.strip_text(value)
      utf8_text!(value).gsub(STRIP_TEXT_RE, "")
    end

    # UTF-8, or an encoding compatible with it, is used as-is. An ASCII-only
    # string in another encoding is converted. Anything else raises, and the
    # message never includes the string.
    def self.utf8_text!(value)
      ready = value.valid_encoding? && (
        Encoding.compatible?(value.encoding, Encoding::UTF_8) || value.ascii_only?
      )
      raise ArgumentError, "value is not valid UTF-8" unless ready
      return value if Encoding.compatible?(value.encoding, Encoding::UTF_8)

      value.encode(Encoding::UTF_8)
    rescue EncodingError
      raise ArgumentError, "value is not valid UTF-8"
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
    private_class_method :integer_version, :parse_version_string, :utf8_text!
  end
end
