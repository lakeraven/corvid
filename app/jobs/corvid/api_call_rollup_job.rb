# frozen_string_literal: true

module Corvid
  # Rolls up one tenant-month of API call logs. See ApiCallRollupService;
  # the service sets tenant context itself, so arguments are all it needs.
  class ApiCallRollupJob < ::ActiveJob::Base
    def perform(tenant, year, month)
      ApiCallRollupService.roll_up!(tenant: tenant, year: year, month: month)
    end
  end
end
