# frozen_string_literal: true

module Corvid
  # corvid#420: people whose current staff-recorded exemption status is exempt
  # and who have at least one open MedicaidStateFlag. Current status is
  # MedicaidExemptionRecord.current_for, the same latest-recorded_at-then-id
  # rule as status_for. A person with no exemption record is unknown and is
  # left off the list. This is not the 42 CFR 447.51 determination (#622).
  #
  # Identifiers are not logged. Entry#inspect, #to_s, and #pretty_print show
  # person_identifier as [FILTERED]; the reader still returns the value.
  class ExemptionAtRiskWorklist
    Entry = Data.define(:person_identifier, :flag_types, :earliest_flagged_on, :exemption_record) do
      def inspect
        "#<data #{self.class.name} person_identifier: \"[FILTERED]\", " \
          "flag_types: #{flag_types.inspect}, earliest_flagged_on: #{earliest_flagged_on.inspect}, " \
          "exemption_record: #{exemption_record.inspect}>"
      end
      alias to_s inspect

      # Data#pretty_print walks each member, which would print the identifier.
      # pp uses this instead, so it shows the same filtered inspect.
      def pretty_print(q)
        q.text(inspect)
      end
    end

    def self.entries(facility_identifier: nil)
      flags = open_flags(facility_identifier)
      identifiers = flags.map { |flag| normalized_person_identifier(flag.person_identifier) }
      records = MedicaidExemptionRecord.current_for(identifiers)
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
        built = flags.group_by { |flag| normalized_person_identifier(flag.person_identifier) }
        built = built.filter_map do |person, person_flags|
          entry_for(person, person_flags, records[person])
        end
        built.sort_by { |entry| [ entry.earliest_flagged_on, entry.person_identifier ] }
      end

      # Same stringify and Unicode-whitespace strip as
      # MedicaidExemptionRecord.current_for, so the flag group and the
      # exemption-row hash share one key.
      def normalized_person_identifier(person_identifier)
        UnicodeWhitespace.strip_edges(person_identifier.to_s)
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
