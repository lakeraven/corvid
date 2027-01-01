# frozen_string_literal: true

module Corvid
  # Registry of resource types a Corvid::Resource row may carry (corvid#334).
  # Types are identified by a lowercase string code. The engine ships three
  # built-in types; hosts can register more from an initializer:
  #
  #   Corvid::ResourceTypeRegistry.register("respite_slot", display_name: "Respite slot")
  #
  # Resource validates resource_type against this registry at validation
  # time, so the list is not duplicated in a database check constraint.
  module ResourceTypeRegistry
    Entry = Struct.new(:code, :display_name, keyword_init: true)

    CODE_FORMAT = /\A[a-z][a-z0-9_]*\z/

    DEFAULTS = [
      { code: "housing_unit", display_name: "Housing unit" },
      { code: "treatment_bed", display_name: "Treatment bed" },
      { code: "in_home_support_slot", display_name: "In-home support slot" }
    ].freeze

    class << self
      # Registers (or replaces) a resource type. Raises ArgumentError for a
      # malformed code or a blank display name; the registry is unchanged.
      def register(code, display_name:)
        ensure_loaded
        code = code.to_s
        unless CODE_FORMAT.match?(code)
          raise ArgumentError, "resource type code must match #{CODE_FORMAT.inspect}, got #{code.inspect}"
        end
        if display_name.nil? || display_name.to_s.strip.empty?
          raise ArgumentError, "resource type #{code.inspect} needs a display_name"
        end

        @entries[code] = build_entry(code, display_name.to_s)
      end

      # The entry for code, or nil when it is nil, blank or not registered.
      def find(code)
        ensure_loaded
        return nil if code.nil?

        @entries[code.to_s]
      end

      def registered?(code)
        !find(code).nil?
      end

      def codes
        ensure_loaded
        @entries.keys
      end

      # Drop host registrations and reload the built-in defaults.
      def reset!
        @entries = nil
        @loaded = false
        ensure_loaded
      end

      private

      def ensure_loaded
        return if @loaded

        @entries = {}
        DEFAULTS.each { |attrs| @entries[attrs[:code]] = build_entry(attrs[:code], attrs[:display_name]) }
        @loaded = true
      end

      def build_entry(code, display_name)
        Entry.new(code: code.dup.freeze, display_name: display_name.dup.freeze).freeze
      end
    end
  end
end
