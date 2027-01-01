# frozen_string_literal: true

module Corvid
  module Claims
    # Shared shape and vault-token checks for inbound claim values.
    module Validation
      TOKEN = /\A[a-z]{2,4}_[0-9A-HJKMNP-TV-Z]{26}\z/
      NPI = /\A[0-9]{10}\z/
      BILL_TYPE = /\A[0-9]{3,4}\z/
      DRG = /\A[0-9]{3,4}\z/
      PROCEDURE = /\A(?:[0-9]{5}|[A-Z][0-9]{4}|[0-9]{4}[A-Z])\z/
      REVENUE = /\A[0-9]{3,4}\z/
      MODIFIER = /\A[A-Z0-9]{2}\z/
      PLACE_OF_SERVICE = /\A[0-9]{2}\z/
      CLAIM_TYPES = %i[professional institutional].freeze

      module_function

      def token?(value)
        value.is_a?(String) && TOKEN.match?(value)
      end

      def patient_token?(value)
        token?(value) && value.start_with?("pt_")
      end

      def frozen_string(value)
        value.is_a?(String) ? value.dup.freeze : value
      end

      def token!(field, value)
        raise ArgumentError, "#{field} must be a vault token" unless token?(value)
      end

      def optional_token!(field, value)
        token!(field, value) unless value.nil?
      end

      def shape!(field, value, pattern)
        return if value.is_a?(String) && pattern.match?(value)

        raise ArgumentError, "#{field} has invalid shape"
      end

      def optional_shape!(field, value, pattern)
        shape!(field, value, pattern) unless value.nil?
      end
    end
  end
end
