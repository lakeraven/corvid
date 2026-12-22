# frozen_string_literal: true

ENV["RAILS_ENV"] = "test"

require_relative "dummy/config/environment"
require "rails/test_help"
require "active_job"
require "active_job/test_helper"
require_relative "../features/support/alternate_resource_exhaustion_helper"

require_relative "support/corvid_table_cleanup"

# Reset state between tests
module ActiveSupport
  class TestCase
    setup do
      ActiveJob::Base.queue_adapter = :test
      Corvid::TenantContext.reset!
      Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }
      clean_corvid_tables!
    end

    teardown do
      Corvid::TenantContext.reset!
    end

    private

    def with_tenant(identifier, &block)
      Corvid::TenantContext.with_tenant(identifier, &block)
    end
  end
end
