# frozen_string_literal: true

# corvid#352: CMS can revise a conversion factor part-way through a
# calendar year. Both conversion-factor tables gain an optional effective
# period inside calendar_year. A nil effective_date means "from Jan 1";
# a nil end_date means "through Dec 31"; a row with both nil is a
# whole-year row, which is how every existing row reads.
#
# The (calendar_year, locality) unique index becomes
# (calendar_year, locality, effective_date) NULLS NOT DISTINCT, so two
# whole-year rows for one year and locality still collide in the
# database, while periods with different start dates can coexist. Gaps
# and overlaps between periods are not prevented here; resolution treats
# them as "could not price" (see Corvid::ConversionFactorPeriods).
class AddEffectivePeriodToCorvidConversionFactors < ActiveRecord::Migration[8.1]
  TABLES = {
    corvid_opps_conversion_factors: "idx_corvid_opps_conversion_factors_cy_locality",
    corvid_asc_conversion_factors: "idx_corvid_asc_conversion_factors_cy_locality"
  }.freeze

  def change
    TABLES.each do |table, old_index|
      add_column table, :effective_date, :date
      add_column table, :end_date, :date

      remove_index table, [ :calendar_year, :locality ], unique: true, name: old_index
      add_index table, [ :calendar_year, :locality, :effective_date ],
                unique: true, nulls_not_distinct: true,
                name: "#{old_index}_effective"
    end
  end
end
