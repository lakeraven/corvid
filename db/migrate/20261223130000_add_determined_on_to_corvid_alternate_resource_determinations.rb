# frozen_string_literal: true

# corvid#1230: the day the payer gave the answer staff recorded. The check's
# freshness window counts from this day, not from when staff entered it
# (recorded_at stays for audit). The table is new and has no rows, so the
# column is added NOT NULL without a default. It cannot precede 2000-01-01
# (the model also refuses a day after today).
class AddDeterminedOnToCorvidAlternateResourceDeterminations < ActiveRecord::Migration[8.1]
  def change
    add_column :corvid_alternate_resource_determinations, :determined_on, :date, null: false

    add_check_constraint :corvid_alternate_resource_determinations,
      "determined_on >= DATE '2000-01-01'",
      name: "corvid_ar_determinations_determined_on_check"
  end
end
