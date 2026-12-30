# frozen_string_literal: true

module Corvid
  # One version of a tribe or community code system, used to check the
  # codes on a tribal affiliation record (#438).
  #
  # Each code is :active or :deprecated. A code that is not listed is
  # :unknown, and a coding from another system is :wrong_system. System
  # and code are compared as exact strings: no case folding, no trimming.
  #
  # The set only answers questions about codes. It never changes or drops
  # a coding; Corvid::UsCoreTribalAffiliation.reconcile turns its answers
  # into flags.
  class TribalAffiliationCodeSet
    STATUSES = %i[active deprecated].freeze

    attr_reader :system, :version, :codes

    def initialize(system:, version:, codes:)
      raise ArgumentError, "system must be a non-blank String" unless non_blank_string?(system)
      raise ArgumentError, "version must be a non-blank String" unless non_blank_string?(version)
      raise ArgumentError, "codes must be a Hash" unless codes.is_a?(Hash)

      @system = system.dup.freeze
      @version = version.dup.freeze
      @codes = codes.each_with_object({}) do |(code, status), out|
        raise ArgumentError, "each code must be a non-blank String" unless non_blank_string?(code)
        raise ArgumentError, "code status must be :active or :deprecated" unless STATUSES.include?(status)

        out[code.dup.freeze] = status
      end.freeze
      freeze
    end

    # :active, :deprecated, :unknown or :wrong_system for a
    # Corvid::UsCoreTribalAffiliation::Coding.
    def status(coding)
      unless coding.is_a?(Corvid::UsCoreTribalAffiliation::Coding)
        raise ArgumentError, "coding must be a Corvid::UsCoreTribalAffiliation::Coding"
      end
      return :wrong_system unless coding.system == system

      codes.fetch(coding.code, :unknown)
    end

    private

    def non_blank_string?(value)
      value.is_a?(String) && !value.strip.empty?
    end
  end
end
