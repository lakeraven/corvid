# frozen_string_literal: true

require "corvid/rcm"

Before("@rcm_coverage_end_date") do
  @coverage_end_parse_result = nil
  @coverage_end_parse_error = nil
end

def parse_coverage_end_value!(raw)
  @coverage_end_parse_error = nil
  @coverage_end_parse_result = Corvid::Rcm::EligibilityDates.parse(raw)
rescue Corvid::Rcm::EligibilityDates::UndeterminedDate => e
  @coverage_end_parse_error = e
  @coverage_end_parse_result = nil
end

When("the coverage end nil is parsed") do
  parse_coverage_end_value!(nil)
end

When("the coverage end {string} is parsed") do |value|
  parse_coverage_end_value!(value)
end

Then("the result is the open-ended marker") do
  assert_same Corvid::Rcm::EligibilityDates::OPEN_ENDED, @coverage_end_parse_result
end

Then("the result is 31 December 2027") do
  assert_equal Date.new(2027, 12, 31), @coverage_end_parse_result
end

Then("the result is 17 March 2001") do
  assert_equal Date.new(2001, 3, 17), @coverage_end_parse_result
end

Then("parsing reports the date could not be determined") do
  assert_kind_of Corvid::Rcm::EligibilityDates::UndeterminedDate, @coverage_end_parse_error,
                 "expected UndeterminedDate, got #{@coverage_end_parse_result.inspect}"
end

Then("the result is not the open-ended marker") do
  refute_same Corvid::Rcm::EligibilityDates::OPEN_ENDED, @coverage_end_parse_result
end
