# frozen_string_literal: true

require "test_helper"

module Corvid
  class ApiCallRollupJobTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    TENANT = "tnt_rollup_a"

    setup do
      Corvid::ApiCallRollup.unscoped.delete_all
      Corvid::ApiCallRollupPeriod.unscoped.delete_all
    end

    teardown do
      clear_enqueued_jobs
    end

    def log!(endpoint:, at:)
      with_tenant(TENANT) do
        Corvid::ApiCallLog.create!(api_name: "pas", endpoint: endpoint, patient_identifier: "pt_syn_001", called_at: at)
      end
    end

    test "is an ActiveJob" do
      assert_operator Corvid::ApiCallRollupJob, :<, ActiveJob::Base
    end

    test "perform rolls up the month and returns the service result" do
      2.times { log!(endpoint: "submit", at: Time.zone.local(2025, 3, 4)) }
      log!(endpoint: "read", at: Time.zone.local(2025, 3, 5))

      result = Corvid::ApiCallRollupJob.perform_now(TENANT, 2025, 3)

      assert_equal :rolled_up, result.status
      assert_equal 3, result.source_calls
      assert_equal true, result.complete
      rows = with_tenant(TENANT) do
        Corvid::ApiCallRollup.where(year: 2025, month: 3).order(:endpoint).pluck(:endpoint, :total_calls)
      end
      assert_equal [ [ "read", 1 ], [ "submit", 2 ] ], rows
    end

    test "perform accepts serialized string arguments" do
      log!(endpoint: "submit", at: Time.zone.local(2025, 3, 4))

      result = Corvid::ApiCallRollupJob.perform_now(TENANT, "2025", "3")

      assert_equal 1, result.source_calls
    end

    test "perform with no source rows writes nothing" do
      result = Corvid::ApiCallRollupJob.perform_now(TENANT, 2025, 3)

      assert_equal :no_source_rows, result.status
      assert_equal 0, Corvid::ApiCallRollup.unscoped.count
      assert_equal 0, Corvid::ApiCallRollupPeriod.unscoped.count
    end

    test "perform inside another tenant's context raises CrossTenantAccessError and writes nothing" do
      log!(endpoint: "submit", at: Time.zone.local(2025, 3, 4))

      with_tenant("tnt_rollup_b") do
        assert_raises(Corvid::CrossTenantAccessError) { Corvid::ApiCallRollupJob.perform_now(TENANT, 2025, 3) }
        assert_equal "tnt_rollup_b", Corvid::TenantContext.current_tenant_identifier
      end

      assert_equal 0, Corvid::ApiCallRollup.unscoped.count
      assert_equal 0, Corvid::ApiCallRollupPeriod.unscoped.count
    end

    test "perform with a padded tenant raises ArgumentError and writes nothing" do
      log!(endpoint: "submit", at: Time.zone.local(2025, 3, 4))

      assert_raises(ArgumentError) { Corvid::ApiCallRollupJob.perform_now(" #{TENANT} ", 2025, 3) }

      assert_equal 0, Corvid::ApiCallRollup.unscoped.count
      assert_equal 0, Corvid::ApiCallRollupPeriod.unscoped.count
    end

    test "perform_later enqueues with tenant, year and month" do
      assert_enqueued_with(job: Corvid::ApiCallRollupJob, args: [ TENANT, 2025, 3 ]) do
        Corvid::ApiCallRollupJob.perform_later(TENANT, 2025, 3)
      end
    end
  end
end
