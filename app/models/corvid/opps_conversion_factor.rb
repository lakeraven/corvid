# frozen_string_literal: true

module Corvid
  # CMS OPPS conversion factor, by calendar year and locality. Locality
  # "NATIONAL" is the fallback row used when no locality-specific rate
  # is loaded. No wage index is stored here: OppsRateProvider takes it
  # from IppsHospitalRate (#369, #370).
  class OppsConversionFactor < Corvid::ApplicationRecord
    self.table_name = "corvid_opps_conversion_factors"

    NATIONAL_LOCALITY = "NATIONAL"

    validates :calendar_year, presence: true
    validates :locality, presence: true
    validates :conversion_factor, presence: true, numericality: { greater_than: 0 }

    # Single round-trip: load both candidate rows and prefer the
    # locality-specific one when both exist. Mirrors
    # Corvid::IppsHospitalRate.lookup.
    def self.lookup(calendar_year:, locality:)
      rows = where(calendar_year: calendar_year, locality: [ locality, NATIONAL_LOCALITY ])
               .index_by(&:locality)
      rows[locality] || rows[NATIONAL_LOCALITY]
    end
  end
end
