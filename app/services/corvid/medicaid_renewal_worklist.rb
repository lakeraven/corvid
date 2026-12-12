# frozen_string_literal: true

module Corvid
  # Renewal-risk worklist from each member's current Medicaid renewal row.
  #
  # The current row is chosen tenant-wide (latest as_of_on, then highest
  # id) before an optional facility filter is applied, so an older row at
  # the requested facility cannot stand in for a newer row elsewhere.
  # The filter keeps a current row at that facility or with no facility,
  # so a member not assigned to any facility stays on the list.
  #
  # A nil renewal_due_on is undetermined: the date is unknown, so the
  # member is listed as could-not-determine, never dropped as "not due".
  # A member with no row is not invented.
  #
  # as_of is a Date on the default reform (Date::ITALY). A Date with a
  # fractional day is refused, not truncated to the whole day.
  #
  # Returned arrays are frozen. Inspection and pretty-print of an Entry
  # and of the worklist omit the member identifier and the dates. The
  # worklist may show the window length and whether a facility filter is
  # set, not the facility value.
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

      # PP would otherwise print every member, including the identifier
      # and the due date.
      def pretty_print(q)
        q.text(inspect)
      end
    end

    def initialize(as_of:, window_days:, facility_identifier: nil)
      @as_of = as_of
      @window_days = window_days
      @facility_identifier = facility_identifier
      validate_as_of!
      validate_window_days!
      validate_facility_identifier!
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

    # Window length and whether a facility filter is set. No member rows,
    # no as-of date, and not the facility value.
    def inspect
      filter_set = !@facility_identifier.nil?
      "#<#{self.class.name} window_days=#{@window_days.inspect} facility_filter=#{filter_set}>"
    end

    def to_s
      inspect
    end

    def pretty_print(q)
      q.text(inspect)
    end

    private

    # A whole-day Date on the default reform (Date::ITALY), the same rule
    # as MedicaidRenewal.calendar_date. A fractional day is refused, not
    # truncated. Fixed message: the caller's value is not echoed.
    def validate_as_of!
      return if @as_of.instance_of?(::Date) && MedicaidRenewal.calendar_date(@as_of).equal?(@as_of)

      raise ArgumentError, "as_of must be a Date"
    end

    def validate_window_days!
      return if @window_days.instance_of?(::Integer) && @window_days.between?(1, 365)

      raise ArgumentError, "window_days must be an Integer from 1 through 365"
    end

    # Fixed message: the caller's value is not echoed.
    def validate_facility_identifier!
      return if facility_identifier_accepted?

      raise ArgumentError, "facility_identifier must be nil or a non-blank String"
    end

    def facility_identifier_accepted?
      return true if @facility_identifier.nil?
      return false unless @facility_identifier.instance_of?(::String)

      stripped = @facility_identifier.strip
      @facility_identifier == stripped && !stripped.empty?
    end

    def window_end
      @as_of + @window_days
    end

    # Current rows for the tenant, then the facility filter on that row.
    # A set facility keeps rows at that facility and rows with no facility.
    def current_rows
      rows = MedicaidRenewal.from(latest_per_patient, MedicaidRenewal.table_name)
      return rows if @facility_identifier.nil?

      facility = MedicaidRenewal.arel_table[:facility_identifier]
      rows.where(facility.eq(@facility_identifier).or(facility.eq(nil)))
    end

    # One current row per member: latest as_of_on, then highest id.
    # DISTINCT ON requires that ORDER BY to stay in this query. Built on
    # MedicaidRenewal so the tenant default scope applies here and again
    # on the outer query.
    def latest_per_patient
      quoted = MedicaidRenewal.quoted_table_name
      MedicaidRenewal
        .select(Arel.sql("DISTINCT ON (patient_identifier) #{quoted}.*"))
        .order(Arel.sql("patient_identifier, as_of_on DESC, id DESC"))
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
