# frozen_string_literal: true

require "test_helper"
require_relative "../../support/conversion_factor_period_contract"

# Mid-year conversion-factor periods (#352) for the OPPS CF table.
class Corvid::OppsConversionFactorTest < ActiveSupport::TestCase
  include ConversionFactorPeriodContract

  private

  def cf_model
    Corvid::OppsConversionFactor
  end
end
