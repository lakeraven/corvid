# frozen_string_literal: true

module Corvid
  # Renewal-risk worklist from each member's current Medicaid renewal row.
  #
  # The current row is chosen tenant-wide (latest as_of_on, then highest
  # id) before an optional facility filter is applied, so an older row at
  # the requested facility cannot stand in for a newer row elsewhere.
  #
  # A nil renewal_due_on is undetermined: the date is unknown, so the
  # member is listed as could-not-determine, never dropped as "not due".
  # A member with no row is not invented.
  #
  # Returned arrays are frozen. Entry and worklist inspection omit the
  # member identifier and the dates.
  class MedicaidRenewalWorklist
    Entry = Data.define(
      :patient_identifier,
      :renewal_due_on,
      :source,
      :as_of_on,
      :status,
      :days_until_due
    ) do
      def inspect
        "#<#{self.class.name} source=#{source.inspect} status=#{status.inspect} " \
          "days_until_due=#{days_until_due.inspect}>"
      end

      def to_s
        inspect
      end
    end

    def initialize(as_of:, window_days:, facility_identifier: nil)
      @as_of = as_of
      @window_days = window_days
      @facility_identifier = facility_identifier
      validate_as_of!
      validate_window_days!
    end

    def entries
      current_rows
        .where.not(renewal_due_on: nil)
        .where(renewal_due_on: ..window_end)
        .order(:renewal_due_on, :patient_identifier)
        .map { |row| entry_for(row) }
        .freeze
    end

    def undetermined
      current_rows
        .where(renewal_due_on: nil)
        .order(:patient_identifier)
        .pluck(:patient_identifier)
        .freeze
    end

    private

    def validate_as_of!
      return if @as_of.instance_of?(::Date)

      raise ArgumentError, "as_of must be a Date"
    end

    def validate_window_days!
      return if @window_days.instance_of?(::Integer) && @window_days.between?(1, 365)

      raise ArgumentError, "window_days must be an Integer from 1 through 365"
    end

    def window_end
      @as_of + @window_days
    end

    # Current rows for the tenant, then the facility filter on that row.
    # Building the relation applies the tenant default scope, including
    # when the table has no rows.
    def current_rows
      rows = MedicaidRenewal.from(MedicaidRenewal.latest_per_patient, MedicaidRenewal.table_name)
      return rows if @facility_identifier.nil?

      rows.where(facility_identifier: @facility_identifier)
    end

    def entry_for(row)
      days = (row.renewal_due_on - @as_of).to_i
      Entry.new(
        patient_identifier: row.patient_identifier,
        renewal_due_on: row.renewal_due_on,
        source: row.source,
        as_of_on: row.as_of_on,
        status: (days.negative? ? :overdue : :due_soon),
        days_until_due: days
      )
    end
  end
end
