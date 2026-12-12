# frozen_string_literal: true

# corvid#420: recorded_at is a real moment. Infinity is not a time, and a
# value before 2000-01-01 is a mistyped date, not a status that was recorded.
class AddRecordedAtBoundsToCorvidMedicaidExemptionRecords < ActiveRecord::Migration[8.1]
  def change
    add_check_constraint :corvid_medicaid_exemption_records,
                         "isfinite(recorded_at) AND recorded_at >= '2000-01-01'",
                         name: "corvid_medicaid_exemption_records_recorded_at_check"
  end
end
