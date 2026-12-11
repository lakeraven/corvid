# frozen_string_literal: true

module Corvid
  module Permissions
    # Adapts a host VistA user to +corvid_can?+ using the host's own map of
    # capability to security-key name. Corvid ships no key names. A mapped
    # name is nil or a String. A DUZ counts only when it is a positive
    # internal entry number. #inspect lists the mapped capability names and
    # does not show the wrapped user or the key names.
    class VistaUser
      def initialize(user, security_keys:)
        @security_keys = freeze_security_keys(security_keys)
        @user = user
      end

      def corvid_can?(capability)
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
      # then yield another set to the copy.
      def freeze_security_keys(security_keys)
        unless security_keys.is_a?(Hash)
          raise ArgumentError, "security_keys must be a Hash (got #{security_keys.class})"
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
        return "unknown capability :#{capability.name}" if capability.is_a?(Symbol)

        "unknown capability key of class #{capability.class}"
      end

      def freeze_key_name(key_name)
        return nil if nil.equal?(key_name)
        unless key_name.is_a?(String)
          raise ArgumentError, "security key name must be nil or a String (got #{key_name.class})"
        end

        key_name.dup.freeze
      end

      def blank_key?(key_name)
        nil.equal?(key_name) || key_name.strip.empty?
      end

      def vista_interface?
        return false if nil.equal?(@user)

        @user.respond_to?(:duz) && @user.respond_to?(:has_key?)
      end

      def duz_present?
        duz = @user.duz
        return true if duz.is_a?(Integer) && duz.positive?
        return true if duz.is_a?(String) && duz.match?(/\A[1-9]\d*\z/)

        false
      end

      def strict_boolean(answer)
        return true if true.equal?(answer)
        return false if false.equal?(answer)

        nil
      end
    end
  end
end
