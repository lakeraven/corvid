# frozen_string_literal: true

module Corvid
  # One row per tenant-month that ApiCallRollupService has rolled up.
  # Its presence is what distinguishes "rolled up, zero calls for this api"
  # from "never rolled up". complete means the month plus the one-day settle
  # period had passed at some run and is never cleared; a row backdated into
  # a complete month is counted only on re-run. rolled_up_at is the latest
  # effective run time and never moves backwards. time_zone is the zone the
  # month was bounded in; every period of a tenant shares it, enforced by
  # ApiCallRollupService under the tenant lock.
  class ApiCallRollupPeriod < Corvid::ApplicationRecord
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
