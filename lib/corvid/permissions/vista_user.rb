# frozen_string_literal: true

module Corvid
  module Permissions
    # Adapts a host VistA user to +corvid_can?+ using the host's own map of
    # capability to security-key name. Corvid ships no key names. A mapped
    # name is nil or a plain String. A DUZ counts only when it is a plain
    # Integer greater than 0, or a plain String of digits that does not
    # start with 0. #inspect lists the mapped capability names and does not
    # show the wrapped user or the key names.
    class VistaUser
      def initialize(user, security_keys:)
        @security_keys = freeze_security_keys(security_keys)
        @user = user
      end

      # Array#include? sends Symbol#==, so an object that only claims to be
      # equal to a capability cannot match.
      def corvid_can?(capability)
        return false unless CAPABILITIES.include?(capability)

        key_name = @security_keys[capability]
        return false if blank_key?(key_name)
        return nil unless vista_interface?
        return nil unless duz_present?

        strict_boolean(@user.has_key?(key_name))
      end

      def inspect
        names = @security_keys.keys.map(&:to_s).join(", ")
        "#<#{self.class} capabilities=[#{names}]>"
      end

      private

      # One pass, so a Hash subclass cannot validate one set of keys and
      # then yield another set to the copy. kind_of? is Kernel's method,
      # read through an unbound method, so the object cannot pretend to
      # be a Hash.
      def freeze_security_keys(security_keys)
        unless real_kind_of?(security_keys, Hash)
          raise ArgumentError, "security_keys must be a Hash (got #{real_class_name(security_keys)})"
        end

        copy = {}
        security_keys.each do |capability, key_name|
          copy[capability] = copied_key_name(capability, key_name)
        end
        copy.freeze
      end

      def copied_key_name(capability, key_name)
        unless CAPABILITIES.include?(capability)
          raise ArgumentError, unknown_capability_message(capability)
        end

        freeze_key_name(key_name)
      end

      def unknown_capability_message(capability)
        if exact_class?(capability, Symbol)
          "unknown capability :#{symbol_name(capability)}"
        else
          "unknown capability key of class #{real_class_name(capability)}"
        end
      end

      def freeze_key_name(key_name)
        return nil if nil.equal?(key_name)
        unless exact_class?(key_name, String)
          raise ArgumentError, "security key name must be nil or a plain String (got #{real_class_name(key_name)})"
        end

        String.new(key_name).freeze
      end

      def blank_key?(key_name)
        nil.equal?(key_name) || key_name.strip.empty?
      end

      def vista_interface?
        return false if nil.equal?(@user)

        @user.respond_to?(:duz) && @user.respond_to?(:has_key?)
      end

      # The class comes from Kernel#class. +0 < duz+ sends Integer#< to the
      # literal. The digit check sends Regexp#match? to the pattern.
      def duz_present?
        duz = @user.duz
        return true if exact_class?(duz, Integer) && 0 < duz
        return true if exact_class?(duz, String) && /\A[1-9]\d*\z/.match?(duz)

        false
      end

      def strict_boolean(answer)
        return true if true.equal?(answer)
        return false if false.equal?(answer)

        nil
      end

      # equal? is sent to the trusted class, so a caller-defined class
      # cannot answer it.
      def exact_class?(object, expected)
        expected.equal?(real_class(object))
      end

      def real_class(object)
        ::Kernel.instance_method(:class).bind_call(object)
      end

      def real_class_name(object)
        ::Module.instance_method(:to_s).bind_call(real_class(object))
      end

      def real_kind_of?(object, expected)
        ::Kernel.instance_method(:kind_of?).bind_call(object, expected)
      end

      def symbol_name(symbol)
        ::Symbol.instance_method(:to_s).bind_call(symbol)
      end
    end
  end
end
