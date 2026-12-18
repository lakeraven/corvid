# frozen_string_literal: true

require "test_helper"

# corvid#963: the result carries an authorization number only when covered.
class Corvid::CoverageConfirmationResultTest < ActiveSupport::TestCase
  Result = Corvid::CoverageConfirmationResult

  test "covered carries its authorization number" do
    result = Result.new(answer: :covered, reason: :authorized, authorization_number: "AUTH-963-0001")
    assert_equal "AUTH-963-0001", result.authorization_number
  end

  test "covered without an authorization number is refused" do
    [ nil, "", "   " ].each do |blank|
      assert_raises(ArgumentError) { Result.new(answer: :covered, reason: :authorized, authorization_number: blank) }
    end
  end

  test "any other answer with an authorization number is refused" do
    %i[pending not_covered could_not_determine].each do |answer|
      assert_raises(ArgumentError) { Result.new(answer: answer, reason: :x, authorization_number: "AUTH-963-0001") }
      assert_raises(ArgumentError) { Result.new(answer: answer, reason: :x, authorization_number: "") }
      assert_nil Result.new(answer: answer, reason: :x, authorization_number: nil).authorization_number
    end
  end

  test "an unknown answer or a non-symbol reason is refused" do
    assert_raises(ArgumentError) { Result.new(answer: :maybe, reason: :x, authorization_number: nil) }
    assert_raises(ArgumentError) { Result.new(answer: "pending", reason: :in_review, authorization_number: nil) }
    assert_raises(ArgumentError) { Result.new(answer: :pending, reason: "in_review", authorization_number: nil) }
  end
end
