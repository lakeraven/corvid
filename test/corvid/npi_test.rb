# frozen_string_literal: true

require "minitest/autorun"
require "corvid/npi"
require "corvid/rcm"

# corvid#147 (slice 1): NPI format and check-digit validation. Synthetic
# 9-prefixed numbers only; none is issued to a real provider.
class Corvid::NpiTest < Minitest::Test
  VALID = %w[9000000015 9000000023 9000000031 9123456789 9876543213].freeze

  def test_synthetic_npis_with_a_correct_check_digit_are_valid
    VALID.each do |npi|
      assert_equal true, Corvid::Npi.valid?(npi), npi
    end
  end

  def test_a_changed_check_digit_is_invalid
    VALID.each do |npi|
      wrong = npi[0, 9] + ((npi[9].to_i + 1) % 10).to_s
      assert_equal false, Corvid::Npi.valid?(wrong), wrong
    end
    assert_equal false, Corvid::Npi.valid?("9000000016")
  end

  def test_a_changed_body_digit_is_invalid
    assert_equal false, Corvid::Npi.valid?("9000000115")
    assert_equal false, Corvid::Npi.valid?("9100000015")
  end

  def test_nil_and_empty_are_invalid
    assert_equal false, Corvid::Npi.valid?(nil)
    assert_equal false, Corvid::Npi.valid?("")
    assert_equal false, Corvid::Npi.valid?("   ")
  end

  def test_wrong_lengths_are_invalid
    assert_equal false, Corvid::Npi.valid?("900000001")
    assert_equal false, Corvid::Npi.valid?("90000000150")
    assert_equal false, Corvid::Npi.valid?("09000000015")
  end

  def test_letters_and_punctuation_are_invalid
    [ "900000001A", "A900000001", "9000-00001", "9000.00001", "+900000001", "-900000001" ].each do |bad|
      assert_equal false, Corvid::Npi.valid?(bad), bad.inspect
    end
  end

  def test_leading_or_trailing_whitespace_is_invalid_not_stripped
    [ " 9000000015", "9000000015 ", "9000000015\n", "\t9000000015", "\n9000000015" ].each do |padded|
      assert_equal false, Corvid::Npi.valid?(padded), padded.inspect
    end
  end

  def test_a_newline_in_the_middle_is_invalid
    assert_equal false, Corvid::Npi.valid?("9000000015\n9000000023")
  end

  def test_full_width_and_other_non_ascii_digits_are_invalid
    ascii = "9000000015"
    full_width = ascii.chars.map { |c| (0xFF10 + c.to_i).chr(Encoding::UTF_8) }.join
    arabic_indic = ascii.chars.map { |c| (0x0660 + c.to_i).chr(Encoding::UTF_8) }.join
    devanagari = ascii.chars.map { |c| (0x0966 + c.to_i).chr(Encoding::UTF_8) }.join
    mixed = "900000001" + (0xFF15).chr(Encoding::UTF_8)
    [ full_width, arabic_indic, devanagari, mixed ].each do |bad|
      assert_equal 10, bad.length
      assert_equal false, Corvid::Npi.valid?(bad), bad.inspect
    end
  end

  def test_an_integer_is_invalid_even_with_a_correct_check_digit
    assert_equal false, Corvid::Npi.valid?(9_000_000_015)
    assert_equal false, Corvid::Npi.valid?(9_123_456_789)
  end

  def test_other_non_strings_are_invalid
    [
      :"9000000015",
      [ "9000000015" ],
      { npi: "9000000015" },
      9_000_000_015.0,
      Rational(9_000_000_015),
      true,
      false,
      Object.new
    ].each do |bad|
      assert_equal false, Corvid::Npi.valid?(bad), bad.class.name
    end
  end

  def test_an_object_that_converts_to_a_valid_string_is_not_trusted_as_an_npi
    converts = Object.new
    def converts.to_s = "9000000015"
    def converts.to_str = "9000000015"
    assert_equal false, Corvid::Npi.valid?(converts)
  end

  def test_never_raises
    inputs = [ nil, "", 1, 1.5, :x, [], {}, Object.new, BasicObject.new, "\xFF\xFE".b, "\xFF900000001".b, "9" * 10_000 ]
    inputs.each_with_index do |input, index|
      result = nil
      begin
        result = Corvid::Npi.valid?(input)
      rescue StandardError => e
        flunk "valid? raised #{e.class} for input ##{index}"
      end
      assert_equal false, result, "input ##{index}"
    end
  end

  def test_an_invalid_utf8_string_of_ten_bytes_is_invalid_and_does_not_raise
    bad = "900000001\xFF".dup.force_encoding(Encoding::UTF_8)
    refute bad.valid_encoding?
    assert_equal false, Corvid::Npi.valid?(bad)
  end

  def test_returns_a_boolean_not_a_truthy_value
    assert_same true, Corvid::Npi.valid?("9000000015")
    assert_same false, Corvid::Npi.valid?("9000000016")
  end

  def test_a_frozen_string_is_accepted
    assert_equal true, Corvid::Npi.valid?("9000000015".dup.freeze)
  end

  def test_agrees_with_the_scrub_check_on_every_ten_ascii_digit_string
    candidates = VALID + %w[9000000016 9000000010 9000000000 9999999999 9111111112]
    (0..9).each { |d| candidates << "900000001#{d}" }
    candidates.uniq.each do |npi|
      assert_equal Corvid::Rcm::ScrubChecks.npi_check_digit_valid?(npi),
                   Corvid::Npi.valid?(npi),
                   npi
    end
  end

  def test_exactly_one_check_digit_completes_each_nine_digit_body
    %w[900000001 912345678 987654321 900000000 911111111].each do |body|
      valid_digits = (0..9).select { |d| Corvid::Npi.valid?("#{body}#{d}") }
      assert_equal 1, valid_digits.size, body
    end
  end
end
