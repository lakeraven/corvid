# frozen_string_literal: true

module Corvid
  module Claims
    # A claim is priced only when its provider can be compared with every
    # CAH listing in effect on the service date and matches none.
    class CahDetermination
      NPI = /\A\d{10}\z/
      CCN = /\A\d{2}[0-9A-Z]\d{3}\z/

      def initialize
        @listings = CahFacility.all.to_a
        crosswalk = NpiCcnCrosswalk.all.to_a
        @by_npi = crosswalk.group_by { |row| norm(row.npi) }
        @by_ccn = crosswalk.group_by { |row| norm(row.ccn) }
        @ccns = {}
        @npis = {}
        @snapshots = {}
      end

      def unavailable_reason(vendor_id, on)
        vendor = norm(vendor_id)
        return "CAH status unknown: missing vendor_id" if vendor.empty?

        snap = snapshot(on)
        return "CAH status unknown: missing CAH registry" if snap[:active].empty?
        return "pricing not adjudication-grade" if ids_for_claim(vendor, on).any? { |id| snap[:ids][id] }

        npi = vendor.match?(NPI)
        return "CAH status unknown: vendor_id is not a CCN or NPI" unless npi || vendor.match?(CCN)
        return "CAH status unknown: missing CCN for vendor NPI" if npi && !ccn_shaped?(ccns_for(vendor, on))
        snap[:blocked]
      end

      private

      def snapshot(on)
        @snapshots[on] ||= begin
          active = @listings.select { |row| row.effective_date <= on && (row.end_date.nil? || row.end_date >= on) }
          ids = {}
          active.each { |row| ids_for_listing(row, on).each { |id| ids[id] = true } }
          { ids: ids, active: active, blocked: blocked_reason(active, on) }
        end
      end

      def blocked_reason(active, on)
        bad = active.reject { |row| comparable?(row, on) }
        return if bad.empty?
        return "CAH status unknown: CAH listing CCN is not a CCN" if bad.any? { |row| !norm(row.ccn).empty? }

        "CAH status unknown: missing CCN for an NPI-only CAH listing"
      end

      def comparable?(row, on)
        return true if norm(row.ccn).match?(CCN)

        npi = norm(row.npi)
        npi.match?(NPI) && ccn_shaped?(ccns_for(npi, on))
      end

      def ccn_shaped?(ccns)
        ccns.any? && ccns.all? { |ccn| ccn.match?(CCN) }
      end

      def ids_for_claim(vendor, on)
        ids = [ vendor ]
        ids.concat(ccns_for(vendor, on)) if vendor.match?(NPI)
        ids.concat(npis_for(vendor, on)) if vendor.match?(CCN)
        ids
      end

      def ids_for_listing(row, on)
        ccn, npi = norm(row.ccn), norm(row.npi)
        ids = [ ccn, npi ].reject(&:empty?)
        ids.concat(ccns_for(npi, on)) unless npi.empty?
        ids.concat(npis_for(ccn, on)) unless ccn.empty?
        ids
      end

      def ccns_for(npi, on)
        @ccns[[ npi, on ]] ||= begin
          rows = rows_on(@by_npi[npi], on)
          latest = rows.map(&:source_release).compact.max
          rows.select { |row| row.source_release == latest }.filter_map { |row| norm(row.ccn).presence }.uniq
        end
      end

      def npis_for(ccn, on)
        @npis[[ ccn, on ]] ||= rows_on(@by_ccn[ccn], on)
          .map { |row| norm(row.npi) }.uniq.select { |npi| ccns_for(npi, on).include?(ccn) }
      end

      def rows_on(rows, on)
        (rows || []).select do |row|
          (row.effective_date.nil? || row.effective_date <= on) && (row.end_date.nil? || row.end_date >= on)
        end
      end

      def norm(value)
        value.to_s.strip.upcase
      end
    end
  end
end
