# frozen_string_literal: true

module Corvid
  # corvid#420: people whose current staff-recorded exemption status is exempt
  # and who have at least one open MedicaidStateFlag. Current status is
  # MedicaidExemptionRecord.current_for, the same latest-recorded_at-then-id
  # rule as status_for. A person with no exemption record is unknown and is
  # left off the list. This is not the 42 CFR 447.51 determination (#622).
  #
  # Identifiers are not logged. Entry#inspect and #to_s show person_identifier
  # as [FILTERED]; the reader still returns the value.
  class ExemptionAtRiskWorklist
    Entry = Data.define(:person_identifier, :flag_types, :earliest_flagged_on, :exemption_record) do
      def inspect
        "#<data #{self.class.name} person_identifier: \"[FILTERED]\", " \
          "flag_types: #{flag_types.inspect}, earliest_flagged_on: #{earliest_flagged_on.inspect}, " \
          "exemption_record: #{exemption_record.inspect}>"
      end
      alias to_s inspect
    end

    def self.entries(facility_identifier: nil)
      flags = open_flags(facility_identifier)
      records = MedicaidExemptionRecord.current_for(flags.map(&:person_identifier))
      entries_for(flags, records)
    end

    class << self
      private

      def open_flags(facility_identifier)
        relation = MedicaidStateFlag.open.select(:person_identifier, :flag_type, :flagged_on)
        relation = relation.where(facility_identifier: facility_identifier) unless facility_identifier.nil?
        relation.to_a
      end

      def entries_for(flags, records)
        built = flags.group_by(&:person_identifier).filter_map do |person, person_flags|
          entry_for(person, person_flags, records[person])
        end
        built.sort_by { |entry| [ entry.earliest_flagged_on, entry.person_identifier ] }
      end

      def entry_for(person, person_flags, record)
        return unless record&.status == "exempt"

        Entry.new(
          person_identifier: person,
          flag_types: person_flags.map(&:flag_type).uniq.sort.freeze,
          earliest_flagged_on: person_flags.map(&:flagged_on).min,
          exemption_record: record
        )
      end
    end
  end
end
