# frozen_string_literal: true

require "test_helper"

module Corvid
  class ApiCallRollupTest < ActiveSupport::TestCase
    TENANT = "tnt_rollup_a"

    setup do
      Corvid::ApiCallRollup.unscoped.delete_all
      Corvid::ApiCallRollupPeriod.unscoped.delete_all
    end

    def rollup_attrs(**overrides)
      { tenant_identifier: TENANT, api_name: "pas", endpoint: "submit", year: 2025, month: 3, total_calls: 1 }
        .merge(overrides)
    end

    def period_attrs(**overrides)
      { tenant_identifier: TENANT, year: 2025, month: 3, complete: true, source_calls: 1, rolled_up_at: Time.zone.local(2025, 4, 1),
        time_zone: "Etc/UTC" }
        .merge(overrides)
    end

    test "uses the corvid_api_call_rollups table and is tenant scoped" do
      assert_equal "corvid_api_call_rollups", Corvid::ApiCallRollup.table_name
      assert_includes Corvid::ApiCallRollup.ancestors, Corvid::TenantScoped
    end

    test "default scope raises without a tenant" do
      Corvid::TenantContext.reset!
      assert_raises(Corvid::MissingTenantContextError) { Corvid::ApiCallRollup.count }
    end

    test "duplicate key is rejected by the database" do
      with_tenant(TENANT) do
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs ])
        assert_raises(ActiveRecord::RecordNotUnique) do
          in_savepoint { Corvid::ApiCallRollup.insert_all!([ rollup_attrs(total_calls: 5) ]) }
        end
      end
    end

    test "the same key for a different tenant, endpoint, api or month is allowed" do
      with_tenant(TENANT) do
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs ])
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs(endpoint: "read") ])
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs(api_name: "patient_access") ])
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs(month: 4) ])
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs(year: 2024) ])
      end
      with_tenant("tnt_rollup_b") do
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs(tenant_identifier: "tnt_rollup_b") ])
      end
      assert_equal 6, Corvid::ApiCallRollup.unscoped.count
    end

    test "month outside 1..12 is rejected by the database" do
      with_tenant(TENANT) do
        [ 0, 13 ].each do |bad|
          assert_raises(ActiveRecord::StatementInvalid, "month #{bad}") do
            in_savepoint { Corvid::ApiCallRollup.insert_all!([ rollup_attrs(month: bad) ]) }
          end
        end
      end
      assert_equal 0, Corvid::ApiCallRollup.unscoped.count
    end

    test "updating month out of range is rejected by the database" do
      with_tenant(TENANT) do
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs ])
        row = Corvid::ApiCallRollup.first
        assert_raises(ActiveRecord::StatementInvalid) { in_savepoint { row.update_columns(month: 13) } }
        assert_equal 3, row.reload.month
      end
    end

    test "negative total_calls is rejected by the database" do
      with_tenant(TENANT) do
        assert_raises(ActiveRecord::StatementInvalid) do
          in_savepoint { Corvid::ApiCallRollup.insert_all!([ rollup_attrs(total_calls: -1) ]) }
        end
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs ])
        row = Corvid::ApiCallRollup.first
        assert_raises(ActiveRecord::StatementInvalid) { in_savepoint { row.update_columns(total_calls: -1) } }
        assert_equal 1, row.reload.total_calls
      end
    end

    test "save rejects month out of range and negative total_calls" do
      with_tenant(TENANT) do
        assert_raises(ActiveRecord::RecordInvalid, ActiveRecord::StatementInvalid) do
          in_savepoint { Corvid::ApiCallRollup.create!(rollup_attrs(month: 13)) }
        end
        assert_raises(ActiveRecord::RecordInvalid, ActiveRecord::StatementInvalid) do
          in_savepoint { Corvid::ApiCallRollup.create!(rollup_attrs(total_calls: -1)) }
        end
      end
      assert_equal 0, Corvid::ApiCallRollup.unscoped.count
    end

    test "total_calls holds values beyond 32-bit range" do
      with_tenant(TENANT) do
        Corvid::ApiCallRollup.insert_all!([ rollup_attrs(total_calls: 3_000_000_000) ])
        assert_equal 3_000_000_000, Corvid::ApiCallRollup.first.total_calls
      end
    end

    test "period uses its own table, is tenant scoped, and raises without a tenant" do
      assert_equal "corvid_api_call_rollup_periods", Corvid::ApiCallRollupPeriod.table_name
      assert_includes Corvid::ApiCallRollupPeriod.ancestors, Corvid::TenantScoped
      Corvid::TenantContext.reset!
      assert_raises(Corvid::MissingTenantContextError) { Corvid::ApiCallRollupPeriod.count }
    end

    test "period is unique per tenant, year and month" do
      with_tenant(TENANT) do
        Corvid::ApiCallRollupPeriod.insert_all!([ period_attrs ])
        assert_raises(ActiveRecord::RecordNotUnique) do
          in_savepoint { Corvid::ApiCallRollupPeriod.insert_all!([ period_attrs(complete: false) ]) }
        end
      end
    end

    test "period without time_zone is rejected by the database" do
      with_tenant(TENANT) do
        assert_raises(ActiveRecord::NotNullViolation) do
          in_savepoint { Corvid::ApiCallRollupPeriod.insert_all!([ period_attrs(time_zone: nil) ]) }
        end
        attrs = period_attrs.except(:time_zone)
        assert_raises(ActiveRecord::NotNullViolation) do
          in_savepoint { Corvid::ApiCallRollupPeriod.insert_all!([ attrs ]) }
        end
      end
      assert_equal 0, Corvid::ApiCallRollupPeriod.unscoped.count
    end

    test "period stores its time_zone" do
      with_tenant(TENANT) do
        Corvid::ApiCallRollupPeriod.insert_all!([ period_attrs(time_zone: "America/New_York") ])
        assert_equal "America/New_York", Corvid::ApiCallRollupPeriod.first.time_zone
      end
    end

    test "period source_calls holds values beyond 32-bit range" do
      with_tenant(TENANT) do
        Corvid::ApiCallRollupPeriod.insert_all!([ period_attrs(source_calls: 3_000_000_000) ])
        assert_equal 3_000_000_000, Corvid::ApiCallRollupPeriod.first.source_calls
      end
    end

    private

    def in_savepoint(&block) = ActiveRecord::Base.transaction(requires_new: true, &block)
  end
end
