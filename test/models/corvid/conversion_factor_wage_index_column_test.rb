# frozen_string_literal: true

require "test_helper"

# #370: the ASC and OPPS rate providers take the wage index from
# Corvid::IppsHospitalRate (#369). The `wage_index` column on the two
# conversion-factor tables was written but never read, so it is dropped.
# The IPPS hospital-rate wage index stays — it is the one that prices.
class Corvid::ConversionFactorWageIndexColumnTest < ActiveSupport::TestCase
  test "ASC conversion factors have no wage_index column" do
    Corvid::AscConversionFactor.reset_column_information
    refute_includes Corvid::AscConversionFactor.column_names, "wage_index"
  end

  test "OPPS conversion factors have no wage_index column" do
    Corvid::OppsConversionFactor.reset_column_information
    refute_includes Corvid::OppsConversionFactor.column_names, "wage_index"
  end

  test "IPPS hospital rates keep their wage_index column" do
    Corvid::IppsHospitalRate.reset_column_information
    assert_includes Corvid::IppsHospitalRate.column_names, "wage_index"
  end

  test "an ASC conversion factor saves with only year, locality and CF" do
    cf = Corvid::AscConversionFactor.new(calendar_year: 2026, locality: "NATIONAL", conversion_factor: 56.322)
    assert cf.valid?, cf.errors.full_messages.to_sentence
    refute cf.has_attribute?(:wage_index)
  end

  test "an OPPS conversion factor saves with only year, locality and CF" do
    cf = Corvid::OppsConversionFactor.new(calendar_year: 2026, locality: "NATIONAL", conversion_factor: 89.169)
    assert cf.valid?, cf.errors.full_messages.to_sentence
    refute cf.has_attribute?(:wage_index)
  end
end
