# frozen_string_literal: true

module Corvid
  # CMS ASC conversion factor and wage index, by calendar year and
  # locality. Locality "NATIONAL" is the fallback row used when no
  # locality-specific rate is loaded. A row may cover only part of the
  # year (#352); look rows up with `resolve`, which needs the service
  # date (see Corvid::ConversionFactorPeriods). The ASC CF runs roughly 60% of
  # the OPPS CF — same APC × less money.
  class AscConversionFactor < ::ActiveRecord::Base
    self.table_name = "corvid_asc_conversion_factors"

    NATIONAL_LOCALITY = "NATIONAL"

    include ConversionFactorPeriods

    validates :calendar_year, presence: true
    validates :locality, presence: true
    validates :conversion_factor, presence: true, numericality: { greater_than: 0 }
    validates :wage_index, presence: true, numericality: { greater_than: 0 }
  end
end
