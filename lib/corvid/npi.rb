# frozen_string_literal: true

module Corvid
  # National Provider Identifier format and check digit (corvid#147).
  #
  # valid? is true only for a plain String of exactly ten ASCII digits whose
  # last digit is the Luhn check digit over "80840" followed by the first
  # nine. Nothing is stripped or converted: a padded value, a number, a
  # symbol, or an object that converts to a String is invalid. It never
  # raises, including for a string in an invalid or incompatible encoding.
  module Npi
    FORMAT = /\A[0-9]{10}\z/
    PREFIX = "80840"

    def self.valid?(value)
      return false unless ::String === value && value.instance_of?(::String)
      return false unless value.encoding.ascii_compatible? && value.valid_encoding?
      return false unless FORMAT.match?(value)

      check_digit(value[0, 9]) == value[9].ord - 48
    end

    def self.check_digit(body)
      sum = 0
      (PREFIX + body).bytes.reverse.each_with_index do |byte, index|
        digit = byte - 48
        if index.even?
          digit *= 2
          digit -= 9 if digit > 9
        end
        sum += digit
      end
      (10 - (sum % 10)) % 10
    end
    private_class_method :check_digit
  end
end
