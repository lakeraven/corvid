# frozen_string_literal: true

require "corvid/adapters/ports"

module Corvid
  module Adapters
    # Abstract adapter interface — the contract between the Corvid engine and
    # any EHR/vault backend. The adapter is the *only* way Corvid touches PHI:
    # all identity, clinical, and free-text data flows through this interface.
    #
    # Per ADR 0003, the adapter is also Corvid's vault: free text is stored
    # via store_text/fetch_text and retrieved via dereference for in-memory
    # display. Corvid never persists PHI in its own tables.
    #
    # The contract is split into six ports, one module each under
    # Corvid::Adapters::Ports: Ehr, Vault, ClaimsIntake, Clearinghouse,
    # Payments and Budget. Base includes all six, with a default for every
    # operation. An adapter declares the ports it backs with +claims_ports+
    # and reads them back with +claimed_ports+. Routing each port to a
    # different adapter in AdapterRouter is a later slice; today one adapter
    # serves every port.
    #
    # Built-in implementations:
    #   MockAdapter — in-memory dev/test (NOT a security boundary)
    #   FhirAdapter — generic FHIR R4 client
    #
    # Vendor adapters (e.g. RPMS, IRIS, Clearinghouse) live in private repos.
    class Base
      include Ports::Ehr
      include Ports::Vault
      include Ports::ClaimsIntake
      include Ports::Clearinghouse
      include Ports::Payments
      include Ports::Budget

      # Every operation defined by the ports, as an Array of Symbols.
      def self.port_operations
        Ports.operations
      end

      # The ports this adapter class backs, a frozen sorted Array of Symbols.
      # Subclasses inherit their parent's claim unless they declare their own.
      def self.claimed_ports
        return @claimed_ports if defined?(@claimed_ports)

        superclass.respond_to?(:claimed_ports) ? superclass.claimed_ports : [].freeze
      end

      # Declare the ports this adapter class backs. An unknown port name
      # raises ArgumentError and records nothing.
      def self.claims_ports(*names)
        raise ArgumentError, "claims_ports needs at least one port name, got nil" if names.any?(&:nil?)

        names = names.flatten
        raise ArgumentError, "claims_ports needs at least one port name" if names.empty?

        bad = names.reject { |n| n.is_a?(Symbol) || n.is_a?(String) }
        raise ArgumentError, "port names must be Symbols or Strings, got #{bad.inspect}" unless bad.empty?

        names = names.map(&:to_sym)
        unknown = names - Ports::ALL.keys
        unless unknown.empty?
          raise ArgumentError, "unknown adapter port(s): #{unknown.inspect}; known: #{Ports::ALL.keys.sort.inspect}"
        end

        @claimed_ports = names.uniq.sort.freeze
      end


      # Missing or unrecognized confidence is not :verified.
      TRIBAL_CONFIDENCE_VALUES = %i[verified stale unavailable].freeze

      private

      # Canonical blood-quantum hash. nil stays nil. Strings keep their
      # display text; numerics display via their usual decimal spelling.
      def normalize_blood_quantum(value)
        scalar = unwrap_blood_quantum(value)
        return nil if scalar.nil?

        case scalar
        when Numeric
          { display: blood_quantum_numeric_display(scalar), decimal: scalar.to_f }
        when String
          blood_quantum_from_string(scalar)
        end
      end

      # Allow-list: an exact documented Symbol, or its exact String spelling
      # (FHIR sends valueString). Anything else, including blank, other case
      # or padding, is :unavailable. Never raises.
      def normalize_tribal_confidence(value)
        return :unavailable unless value.is_a?(Symbol) || value.is_a?(String)

        symbol = value.to_sym
        TRIBAL_CONFIDENCE_VALUES.include?(symbol) ? symbol : :unavailable
      end

      def unwrap_blood_quantum(value)
        return value unless value.is_a?(Hash)

        %i[display fraction value blood_quantum decimal].each do |key|
          raw = value.key?(key) ? value[key] : value[key.to_s]
          return raw unless raw.nil?
        end

        nil
      end

      def blood_quantum_from_string(text)
        display = text.strip
        return nil if display.empty?

        { display: display, decimal: parse_blood_quantum_decimal(display) }
      end

      def parse_blood_quantum_decimal(display)
        Rational(display).to_f
      rescue ArgumentError, ZeroDivisionError
        nil
      end

      def blood_quantum_numeric_display(number)
        return number.to_s if number.is_a?(Integer) || number.is_a?(Float)

        number.to_f.to_s
      end
    end
  end
end
