# frozen_string_literal: true

module Corvid
  # One row per tenant-month that ApiCallRollupService has rolled up.
  # Its presence is what distinguishes "rolled up, zero calls for this api"
  # from "never rolled up"; complete is false while the month is still open.
  class ApiCallRollupPeriod < ::ActiveRecord::Base
    self.table_name = "corvid_api_call_rollup_periods"

    include TenantScoped

    validates :year, presence: true, numericality: { only_integer: true }
    validates :month, presence: true, numericality: { only_integer: true, in: 1..12 }
    validates :complete, inclusion: { in: [ true, false ] }
    validates :source_calls, presence: true, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
    validates :rolled_up_at, presence: true
    validates :time_zone, presence: true
  end
end
