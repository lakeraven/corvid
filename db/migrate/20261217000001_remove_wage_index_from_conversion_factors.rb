# frozen_string_literal: true

# corvid#370: the ASC and OPPS rate providers take the wage index from
# corvid_ipps_hospital_rates (#369). The wage_index column on the two
# conversion-factor tables was written but never read, so it is dropped.
# The column definition is given in full so `down` restores it exactly as
# the create migrations defined it. corvid_ipps_hospital_rates.wage_index
# is untouched — it is the one that prices.
class RemoveWageIndexFromConversionFactors < ActiveRecord::Migration[8.1]
  def change
    remove_column :corvid_asc_conversion_factors, :wage_index, :decimal,
                  precision: 8, scale: 4, null: false, default: 1.0
    remove_column :corvid_opps_conversion_factors, :wage_index, :decimal,
                  precision: 8, scale: 4, null: false, default: 1.0
  end
end
