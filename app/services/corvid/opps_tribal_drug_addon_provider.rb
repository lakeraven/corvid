# frozen_string_literal: true

module Corvid
  # Lookup for the OPPS Addendum Q tribal drug add-on (#341). Prices only
  # from a loaded OppsTribalDrugAddon row for the HCPCS, calendar year
  # (date.year, Jan 1 boundary; date must be a Date) and facility class.
  # A year with no rows at all is :year_not_loaded, distinct from a loaded
  # year with no row for the HCPCS and class (:no_addendum_q_row).
  # A HCPCS that is not exactly five ASCII letters or digits after ASCII
  # whitespace is stripped is :invalid_hcpcs, checked before the date and
  # facility class; it is upcased with ASCII-only case mapping.
  # Anything else is :could_not_price with a reason and a nil
  # addon_payment: never zero, never a standard OPPS rate
  # (OppsRateProvider is not consulted).
  module OppsTribalDrugAddonProvider
    SOURCE = :opps_addendum_q
    HCPCS_FORMAT = /\A[A-Za-z0-9]{5}\z/

    Result = Struct.new(:status, :addon_payment, :reason, :release_label, :source_url,
                        :source_checksum_sha256, :calendar_year, keyword_init: true) do
      def priced?
        status == :priced
      end
    end

    class << self
      def lookup(hcpcs_code:, date:, facility_class:)
        hcpcs = hcpcs_code.to_s.strip
        klass = facility_class.to_s.strip.downcase
        return could_not_price(:missing_hcpcs) if hcpcs.empty?
        return could_not_price(:invalid_hcpcs) unless hcpcs.match?(HCPCS_FORMAT)

        hcpcs = hcpcs.upcase(:ascii)
        return could_not_price(:missing_date) if date.nil?
        return could_not_price(:invalid_date) unless calendar_date?(date)
        return could_not_price(:unknown_facility_class) unless OppsTribalDrugAddon::FACILITY_CLASSES.include?(klass)

        year = date.year
        row = OppsTribalDrugAddon.find_by(calendar_year: year, hcpcs_code: hcpcs, facility_class: klass)
        unless row
          reason = OppsTribalDrugAddon.exists?(calendar_year: year) ? :no_addendum_q_row : :year_not_loaded
          return could_not_price(reason, calendar_year: year)
        end

        Result.new(status: :priced, addon_payment: row.addon_payment, reason: nil,
                   release_label: row.release_label, source_url: row.source_url,
                   source_checksum_sha256: row.source_checksum_sha256, calendar_year: row.calendar_year)
      end

      def source
        SOURCE
      end

      private

      # A Date only. A Time, DateTime, String or Integer is refused rather
      # than guessed into a calendar year (a DateTime's year can depend on
      # its zone).
      def calendar_date?(date)
        date.is_a?(Date) && !date.is_a?(DateTime)
      end

      def could_not_price(reason, calendar_year: nil)
        Result.new(status: :could_not_price, addon_payment: nil, reason: reason, calendar_year: calendar_year)
      end
    end
  end
end
