# frozen_string_literal: true

require "test_helper"
require_relative "../../support/conversion_factor_period_contract"

# Mid-year conversion-factor periods (#352) for the ASC CF table.
class Corvid::AscConversionFactorTest < ActiveSupport::TestCase
  include ConversionFactorPeriodContract

  private

  def cf_model
    Corvid::AscConversionFactor
  end
end
