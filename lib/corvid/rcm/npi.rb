# frozen_string_literal: true

module Corvid
  module Rcm
    # The NPI shape and check digit, shared by ChargeBuilder and ScrubChecks.
    # A value is judged exactly as given: callers decide whether to strip it.
    module Npi
      # Exactly ten digits, as written.
      FORMAT = /\A\d{10}\z/
      # The Luhn check runs over this prefix plus the first nine digits.
      LUHN_PREFIX = "80840"

      module_function

      # True only for a String of ten digits whose last digit is the Luhn
      # check digit over 80840 plus the first nine. Anything else is false.
      def valid?(value)
        return false unless value.is_a?(String) && value.match?(FORMAT)

        check_digit(value[0, 9]) == value[9].to_i
      end

      def check_digit(first_nine)
        sum = 0
        "#{LUHN_PREFIX}#{first_nine}".chars.map(&:to_i).reverse.each_with_index do |digit, index|
          sum += index.even? ? doubled(digit) : digit
        end
        (10 - (sum % 10)) % 10
      end
      private_class_method :check_digit

      def doubled(digit)
        value = digit * 2
        value > 9 ? value - 9 : value
      end
      private_class_method :doubled
    end
  end
end
