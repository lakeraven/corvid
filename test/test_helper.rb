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

    # Records a synthetic medical-priority review so existing authorization
    # setups can still complete. Does not replace assertions.
    def record_priority_review!(referral)
      priority = referral.medical_priority
      priority = 2 unless priority.is_a?(Integer) && priority.between?(1, 3)
      Corvid::MedicalPriorityService.review(
        referral,
        priority: priority,
        reviewer: "usr_priority_reviewer",
        rationale: "SYNTHETIC_TEST_PRIORITY_REVIEW_RATIONALE"
      )
    end
  end
end
