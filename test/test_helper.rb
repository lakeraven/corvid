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

    # corvid#328: the database's own clock. A policy's recorded moments
    # (created_at, expires_on_recorded_at) come from it, so travel_to does
    # not move them, and an as_of is placed against it.
    def database_now
      ActiveRecord::Base.connection.uncached { ActiveRecord::Base.connection.select_value("SELECT clock_timestamp()") }.in_time_zone
    end

    # corvid#328, TEST FIXTURES ONLY: arranges a historical policy by moving
    # a just-created policy's recorded moments back to `to` (created_at,
    # updated_at, and expires_on_recorded_at when the policy was created
    # with an expiry). It uses a class-level update_all, which bypasses the
    # model; no application code does this. Use it before any retirement:
    # a later recorded expiry is refused.
    def backdate_policy_recording!(policy, to:)
      stored = Corvid::AlternateResourcePolicy.unscoped.where(id: policy.id)
      created_at, recorded_at = stored.pick(:created_at, :expires_on_recorded_at)
      unless recorded_at.nil? || recorded_at == created_at
        raise ArgumentError, "backdate a policy before retiring it, not after"
      end

      stored.update_all(created_at: to, updated_at: to, expires_on_recorded_at: recorded_at && to)
      policy.reload
    end
  end
end
