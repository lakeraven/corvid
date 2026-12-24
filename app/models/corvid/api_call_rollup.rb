# frozen_string_literal: true

module Corvid
  # Monthly count of API calls per tenant, api and endpoint, written by
  # ApiCallRollupService from corvid_api_call_logs. Counts only; no patient
  # or app identifiers.
  class ApiCallRollup < Corvid::ApplicationRecord
    self.table_name = "corvid_api_call_rollups"

    include TenantScoped

    validates :api_name, presence: true, inclusion: { in: ApiCallLog::API_NAMES }
    validates :endpoint, presence: true
    validates :year, presence: true, numericality: { only_integer: true }
    validates :month, presence: true, numericality: { only_integer: true, in: 1..12 }
    validates :total_calls, presence: true, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  end
end
