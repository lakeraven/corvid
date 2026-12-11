# frozen_string_literal: true

require "digest"

module Corvid
  # Site-configurable PRC policy letters. Citation wording is a person's
  # decision: the shipped block is a placeholder, and a letter refuses to
  # render until a site fills it. Field values can identify a patient, so
  # error messages and the audit record name keys only.
  module PolicyTemplates
    TOKEN_RE = /\{\{(\w+)\}\}/

    class Error < StandardError; end
    class UnknownTemplateError < Error; end
    class UnknownCitationBlockError < Error; end
    class InvalidTemplateError < Error; end
    class UnfilledPlaceholderError < Error; end
    class MissingFieldError < Error; end

    def self.render(key, tenant:, fields:, library: Library.default, rendered_at: Time.current)
      Renderer.new(library: library).render(key, tenant:, fields:, rendered_at:)
    end

    def self.version!(value, label)
      number = Integer(value.to_s, 10)
      raise InvalidTemplateError, "#{label} must be >= 1" if number < 1

      number
    rescue ArgumentError, TypeError
      raise InvalidTemplateError, "#{label} is not an integer"
    end

    def self.freeze_string(value)
      value.frozen? ? value : value.dup.freeze
    end
  end
end
