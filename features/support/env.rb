# frozen_string_literal: true

ENV["RAILS_ENV"] = "test"

# Load the dummy app (engine test host), not cucumber/rails which
# expects config/environment at project root.
require_relative "../../test/dummy/config/environment"
require "active_support/testing/time_helpers"
require "active_job"
require "active_job/test_helper"
require "minitest/assertions"
require_relative "alternate_resource_exhaustion_helper"
require_relative "priority_review_helper"
require_relative "../../test/support/corvid_table_cleanup"

World(Minitest::Assertions)
World(ActiveSupport::Testing::TimeHelpers)
World(ActiveJob::TestHelper)

def assertions
  @assertions ||= 0
end

def assertions=(value)
  @assertions = value
end

After do
  travel_back
end

# Reset tenant context and adapter between scenarios, and clean up after
# the suite so the shared test DB is left empty for subsequent rake test
# runs (cucumber scenarios are not wrapped in transactions).
Before do
  ActiveJob::Base.queue_adapter = :test
  Corvid::PrcFacilityDictionary.reset!
  Corvid::TenantContext.reset!
  # Replace adapter with fresh instance to discard any singleton methods
  # added by scenarios (e.g., mocking submit_claim to raise).
  Corvid.configure { |c| c.adapter = Corvid::Adapters::MockAdapter.new }
  # ProgramRegistry is process-global; reset to defaults so scenario-level
  # host registrations (e.g. "access_bh") don't leak into later scenarios.
  Corvid::ProgramRegistry.reset!
  clean_corvid_tables!
end

# Final sweep so a subsequent `rake test` (against the same test DB)
# doesn't observe residue from the last scenario. Runs once at the end
# of the suite, not per-scenario — the Before hook already guarantees
# intra-suite isolation, so doubling up in an After would just double
# the per-scenario DELETE cost.
AfterAll do
  clean_corvid_tables!
end
