# frozen_string_literal: true

module Corvid
  # Maps RPMS PRC facility codes (e.g., "SEA") to ZIP and Medicare locality
  # so PrcOverpaymentAnalyzer can apply the PFS GPCI for that locality.
  #
  # Hosts can register custom mappings from an initializer to cover their
  # local PRC facility codes.
  #
  # `.cbsa_for` resolves a facility ZIP to a CMS wage area from
  # ZipCbsaCrosswalk, one indexed query per call. With no row for that
  # fiscal year it returns nil. The analyzer records that CBSA on OPPS
  # and ASC results and prices those claims at the NATIONAL wage row.
  # Applying a CBSA wage index waits on the labor-related share: the
  # providers multiply the whole payment by the wage index. IPPS stays
  # on NATIONAL either way (#372).
  module PrcFacilityDictionary
    Entry = Struct.new(:code, :name, :city, :state, :zip, :locality, keyword_init: true)

    # "#####" or "#####-####". Shared with the analyzer so the ZIP gate
    # is not copied. `cbsa_for` behaviour is unchanged.
    WELL_FORMED_ZIP = /\A[0-9]{5}(?:-[0-9]{4})?\z/

    DEFAULTS = [
      # CMS locality 02 = Seattle metro (King, Pierce, Snohomish counties).
      { code: "SEA", name: "Seattle service area", city: "Seattle", state: "WA", zip: "98101", locality: "02" },
      # CMS locality 99 = Washington (rest of state).
      { code: "YAK", name: "Yakima service area", city: "Yakima",  state: "WA", zip: "98901", locality: "99" },
      { code: "OTH", name: "Other WA service area", city: "Other WA", state: "WA", zip: "99201", locality: "99" }
    ].freeze

    class << self
      def register(code, name: nil, city: nil, state: nil, zip: nil, locality: nil)
        ensure_loaded
        @entries[code.to_s] = Entry.new(
          code: code.to_s, name: name, city: city, state: state, zip: zip, locality: locality
        )
      end

      def lookup(code)
        ensure_loaded
        @entries[code.to_s]
      end

      def codes
        ensure_loaded
        @entries.keys
      end

      def reset!
        @entries = nil
        @loaded = false
        ensure_loaded
      end

      # True when `zip` is a String of "#####" or "#####-####".
      def well_formed_zip?(zip)
        zip.is_a?(String) && zip.match?(WELL_FORMED_ZIP)
      end

      # CMS wage area for a facility ZIP in the federal fiscal year of
      # `on` (FY starts October 1; omitted `on` is Date.current).
      # Accepts "#####" or "#####-####". Anything else, or a year with
      # no crosswalk row, returns nil. Each call is one indexed query.
      def cbsa_for(zip:, on: nil)
        normalized = normalized_zip(zip)
        return if normalized.nil?

        year = fiscal_year_for(service_date(on))
        ZipCbsaCrosswalk.find_by(fiscal_year: year, zip: normalized)&.cbsa
      end

      private

      def normalized_zip(zip)
        return unless well_formed_zip?(zip)

        zip[0, 5]
      end

      def service_date(on)
        return Date.current if on.nil?
        return on if on.is_a?(Date)

        raise ArgumentError, "on must be a Date"
      end

      def fiscal_year_for(date)
        date.month >= 10 ? date.year + 1 : date.year
      end

      def ensure_loaded
        return if @loaded

        @entries = {}
        DEFAULTS.each do |attrs|
          @entries[attrs[:code]] = Entry.new(**attrs)
        end
        @loaded = true
      end
    end
  end
end
