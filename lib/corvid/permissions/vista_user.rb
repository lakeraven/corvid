# frozen_string_literal: true

module Corvid
  module Permissions
    # Adapts a host VistA user to +corvid_can?+ using the host's own map of
    # capability to security-key name. Corvid ships no key names. #inspect
    # lists the mapped capability names and does not show the wrapped user.
    class VistaUser
      def initialize(user, security_keys:)
        @security_keys = freeze_security_keys(security_keys)
        @user = user
      end

      def corvid_can?(capability)
        key_name = @security_keys[capability]
        return false if blank_key?(key_name)
        return nil unless vista_interface?
        return nil if duz_absent?

        strict_boolean(@user.has_key?(key_name))
      end

      def inspect
        names = @security_keys.keys.map(&:to_s).join(", ")
        "#<#{self.class} capabilities=[#{names}]>"
      end

      private

      def freeze_security_keys(security_keys)
        validate_security_keys!(security_keys)

        copy = {}
        security_keys.each do |capability, key_name|
          copy[capability] = freeze_key_name(key_name)
        end
        copy.freeze
      end

      def validate_security_keys!(security_keys)
        unless security_keys.is_a?(Hash)
          raise ArgumentError, "security_keys must be a Hash (got #{security_keys.class})"
        end

        security_keys.each_key do |capability|
          next if CAPABILITIES.include?(capability)

          raise ArgumentError, "unknown capability #{capability.inspect}"
        end
      end

      def freeze_key_name(key_name)
        return key_name.dup.freeze if key_name.is_a?(String)

        key_name
      end

      def blank_key?(key_name)
        key_name.to_s.strip.empty?
      end

      def vista_interface?
        return false if nil.equal?(@user)

        @user.respond_to?(:duz) && @user.respond_to?(:has_key?)
      end

      def duz_absent?
        text = @user.duz.to_s.strip
        text.empty? || text == "0"
      end

      def strict_boolean(answer)
        return true if true.equal?(answer)
        return false if false.equal?(answer)

        nil
      end
    end
  end
end
