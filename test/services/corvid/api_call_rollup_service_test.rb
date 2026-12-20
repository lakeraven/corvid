# frozen_string_literal: true

require "test_helper"

module Corvid
  class ApiCallRollupServiceTest < ActiveSupport::TestCase
    TENANT = "tnt_rollup_a"
    OTHER_TENANT = "tnt_rollup_b"
    YEAR = 2025
    MONTH = 3
    BAD_TENANTS = [ " tnt_rollup_a ", "tnt_rollup_a\n", :tnt_rollup_a, nil, "", "   " ].freeze

    setup do
      # Reference the constants directly so these tests fail before the build
      # rather than being skipped by the guarded cleanup in test_helper.
      Corvid::ApiCallRollup.unscoped.delete_all
      Corvid::ApiCallRollupPeriod.unscoped.delete_all
      Corvid::ApiCallRollupService
    end

    def month_start
      Time.zone.local(YEAR, MONTH, 1)
    end

    def month_end
      Time.zone.local(YEAR, MONTH, 1) + 1.month
    end

    def after_month
      Time.zone.local(YEAR, 6, 1)
    end

    def mid_month
      Time.zone.local(YEAR, MONTH, 15, 12)
    end

    def log!(tenant, api: "pas", endpoint: "submit", at: Time.zone.local(YEAR, MONTH, 10, 9), patient: "pt_syn_001")
      with_tenant(tenant) do
        Corvid::ApiCallLog.create!(api_name: api, endpoint: endpoint, patient_identifier: patient, called_at: at)
      end
    end

    def roll_up!(tenant = TENANT, year: YEAR, month: MONTH, now: after_month)
      Corvid::ApiCallRollupService.roll_up!(tenant: tenant, year: year, month: month, now: now)
    end

    def rollup_tuples(tenant = TENANT, year: YEAR, month: MONTH)
      with_tenant(tenant) do
        Corvid::ApiCallRollup.where(year: year, month: month)
          .order(:api_name, :endpoint)
          .pluck(:api_name, :endpoint, :total_calls)
      end
    end

    def rollup_snapshot(tenant = TENANT)
      with_tenant(tenant) { Corvid::ApiCallRollup.order(:id).map(&:attributes) }
    end

    def period(tenant = TENANT, year: YEAR, month: MONTH)
      with_tenant(tenant) { Corvid::ApiCallRollupPeriod.find_by(year: year, month: month) }
    end

    def period_snapshot(tenant = TENANT)
      with_tenant(tenant) { Corvid::ApiCallRollupPeriod.order(:id).map(&:attributes) }
    end

    def all_rollup_rows
      Corvid::ApiCallRollup.unscoped.count + Corvid::ApiCallRollupPeriod.unscoped.count
    end

    def log_snapshot
      Corvid::ApiCallLog.unscoped.order(:id).map(&:attributes)
    end

    def sql_payloads(&block)
      payloads = []
      callback = ->(_name, _start, _finish, _id, payload) { payloads << payload }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
      payloads
    end

    def sql_during(&block)
      sql_payloads(&block).map { |p| p[:sql].to_s }
    end

    def lock_payloads(&block)
      sql_payloads(&block).select { |p| p[:sql].to_s.include?("pg_advisory_xact_lock") }
    end

    def seed_month!
      3.times { log!(TENANT, api: "pas", endpoint: "submit") }
      2.times { log!(TENANT, api: "pas", endpoint: "read") }
      log!(TENANT, api: "patient_access", endpoint: "read")
    end

    # --- roll_up!: counting ------------------------------------------------

    test "counts the tenant-month grouped by api and endpoint" do
      seed_month!

      result = roll_up!

      assert_equal :rolled_up, result.status
      assert_equal 6, result.source_calls
      assert_equal true, result.complete
      assert_equal [
        [ "pas", "read", 2 ],
        [ "pas", "submit", 3 ],
        [ "patient_access", "read", 1 ]
      ], rollup_tuples
    end

    test "writes one period row whose source_calls equals the summed rollup total_calls" do
      seed_month!

      roll_up!

      p = period
      assert p, "expected a period row for the rolled-up month"
      assert_equal 6, p.source_calls
      assert_equal rollup_tuples.sum { |(_, _, n)| n }, p.source_calls
      assert p.rolled_up_at, "rolled_up_at must be set"
      assert_equal 1, with_tenant(TENANT) { Corvid::ApiCallRollupPeriod.count }
    end

    test "accepts numeric strings for year and month" do
      seed_month!

      result = Corvid::ApiCallRollupService.roll_up!(tenant: TENANT, year: YEAR.to_s, month: MONTH.to_s, now: after_month)

      assert_equal :rolled_up, result.status
      assert_equal 6, result.source_calls
      assert_equal 6, period.source_calls
    end

    # --- idempotency and recount ------------------------------------------

    test "re-running with no new rows leaves identical rows and counts" do
      seed_month!

      roll_up!
      first_tuples = rollup_tuples
      first_rollup_count = Corvid::ApiCallRollup.unscoped.count
      first_period_count = Corvid::ApiCallRollupPeriod.unscoped.count

      second = roll_up!

      assert_equal :rolled_up, second.status
      assert_equal 6, second.source_calls
      assert_equal first_tuples, rollup_tuples
      assert_equal first_rollup_count, Corvid::ApiCallRollup.unscoped.count
      assert_equal first_period_count, Corvid::ApiCallRollupPeriod.unscoped.count
      assert_equal 6, period.source_calls
    end

    test "a re-run after a late row replaces counts with the recount rather than adding" do
      seed_month!
      roll_up!(now: mid_month)

      log!(TENANT, api: "pas", endpoint: "submit", at: Time.zone.local(YEAR, MONTH, 20))
      log!(TENANT, api: "provider_access", endpoint: "search", at: Time.zone.local(YEAR, MONTH, 21))

      result = roll_up!

      assert_equal 8, result.source_calls
      assert_equal [
        [ "pas", "read", 2 ],
        [ "pas", "submit", 4 ],
        [ "patient_access", "read", 1 ],
        [ "provider_access", "search", 1 ]
      ], rollup_tuples
      assert_equal 8, period.source_calls
      assert_equal 1, with_tenant(TENANT) { Corvid::ApiCallRollupPeriod.count }
    end

    # --- partial vs complete ------------------------------------------------

    test "a run before the month ends writes complete: false" do
      seed_month!

      result = roll_up!(now: mid_month)

      assert_equal false, result.complete
      assert_equal false, period.complete
    end

    test "a run at the month end plus the settle period writes complete: true" do
      seed_month!

      result = roll_up!(now: month_end + Corvid::ApiCallRollupService::SETTLE_PERIOD)

      assert_equal true, result.complete
      assert_equal true, period.complete
    end

    test "a run one second before the settle period has passed is still partial" do
      seed_month!

      result = roll_up!(now: month_end + Corvid::ApiCallRollupService::SETTLE_PERIOD - 1.second)

      assert_equal false, result.complete
      assert_equal false, period.complete
    end

    test "a run exactly at the month end is still partial inside the settle period" do
      seed_month!

      result = roll_up!(now: month_end)

      assert_equal false, result.complete
      assert_equal false, period.complete
    end

    test "SETTLE_PERIOD is one day" do
      assert_equal 1.day, Corvid::ApiCallRollupService::SETTLE_PERIOD
    end

    test "a caller-supplied future now never marks an open month complete" do
      travel_to Time.zone.local(2026, 3, 15, 12) do
        log!(TENANT, at: Time.zone.local(2026, 3, 10, 9))

        result = roll_up!(year: 2026, month: 3, now: Time.zone.local(2026, 5, 1))

        assert_equal :rolled_up, result.status
        assert_equal false, result.complete
        p = period(year: 2026, month: 3)
        assert_equal false, p.complete
        assert_equal Time.current, p.rolled_up_at, "rolled_up_at must be the effective now, not the future now"
      end
    end

    test "a future now past the settle period is capped at the current time" do
      travel_to Time.zone.local(2026, 4, 1, 12) do
        log!(TENANT, at: Time.zone.local(2026, 3, 10, 9))

        result = roll_up!(year: 2026, month: 3, now: Time.zone.local(2026, 6, 1))

        assert_equal false, result.complete, "2026-04-01 12:00 is inside the settle period for March"
      end
    end

    # --- completeness never regresses ------------------------------------

    test "a complete period stays complete and keeps rolled_up_at after an earlier-now run" do
      seed_month!
      roll_up!(now: after_month)
      assert_equal true, period.complete
      stamped = period.rolled_up_at

      result = roll_up!(now: mid_month)

      assert_equal true, result.complete
      assert_equal true, period.complete
      assert_equal stamped, period.rolled_up_at
      assert_equal 6, period.source_calls
    end

    test "a late backdated row after a complete run is counted on re-run and the period stays complete" do
      seed_month!
      roll_up!(now: after_month)

      log!(TENANT, api: "pas", endpoint: "submit", at: Time.zone.local(YEAR, MONTH, 20))
      later = after_month + 1.day
      result = roll_up!(now: later)

      assert_equal :rolled_up, result.status
      assert_equal 7, result.source_calls
      assert_equal true, result.complete
      assert_equal 7, period.source_calls
      assert_equal true, period.complete
      assert_equal later, period.rolled_up_at
      assert_equal 4, rollup_tuples.find { |(a, e, _)| a == "pas" && e == "submit" }.last
    end

    test "a late backdated row with an earlier now is still counted and the period stays complete" do
      seed_month!
      roll_up!(now: after_month)
      stamped = period.rolled_up_at

      log!(TENANT, api: "pas", endpoint: "read", at: Time.zone.local(YEAR, MONTH, 21))
      result = roll_up!(now: mid_month)

      assert_equal 7, result.source_calls
      assert_equal 7, period.source_calls
      assert_equal true, period.complete
      assert_equal stamped, period.rolled_up_at
    end

    # --- time zone ----------------------------------------------------------

    test "ZoneMismatch is an error class" do
      assert_operator Corvid::ApiCallRollupService::ZoneMismatch, :<, StandardError
    end

    test "the period records the time zone identifier it was rolled up in" do
      seed_month!

      roll_up!

      assert_equal Time.zone.tzinfo.identifier, period.time_zone
      assert_equal "Etc/UTC", period.time_zone
    end

    test "a roll-up under a named zone records that zone's tzinfo identifier" do
      Time.use_zone("Eastern Time (US & Canada)") do
        seed_month!
        roll_up!
      end

      assert_equal "America/New_York", period.time_zone
    end

    test "a re-run in a different zone raises ZoneMismatch and changes nothing" do
      seed_month!
      roll_up!(now: mid_month)
      log!(TENANT, api: "pas", endpoint: "submit", at: Time.zone.local(YEAR, MONTH, 20))
      rollups_before = rollup_snapshot
      periods_before = period_snapshot

      Time.use_zone("Eastern Time (US & Canada)") do
        assert_raises(Corvid::ApiCallRollupService::ZoneMismatch) { roll_up! }
      end

      assert_equal rollups_before, rollup_snapshot
      assert_equal periods_before, period_snapshot
    end

    test "a run for a different month in a different zone raises ZoneMismatch and writes nothing" do
      seed_month!
      roll_up!
      log!(TENANT, at: Time.zone.local(YEAR, MONTH + 1, 10, 9))
      rollups_before = rollup_snapshot
      periods_before = period_snapshot

      Time.use_zone("Eastern Time (US & Canada)") do
        assert_raises(Corvid::ApiCallRollupService::ZoneMismatch) { roll_up!(month: MONTH + 1) }
      end

      assert_equal rollups_before, rollup_snapshot
      assert_equal periods_before, period_snapshot
      assert_nil period(month: MONTH + 1)
    end

    test "a re-run in the same zone is unaffected" do
      Time.use_zone("Eastern Time (US & Canada)") do
        seed_month!
        roll_up!(now: mid_month)
        log!(TENANT, at: Time.zone.local(YEAR, MONTH, 20))

        result = roll_up!

        assert_equal 7, result.source_calls
      end
      assert_equal "America/New_York", period.time_zone
    end

    test "another tenant's zone does not affect this tenant" do
      Time.use_zone("Eastern Time (US & Canada)") do
        log!(OTHER_TENANT)
        roll_up!(OTHER_TENANT)
      end
      seed_month!

      result = roll_up!(TENANT)

      assert_equal 6, result.source_calls
      assert_equal "Etc/UTC", period(TENANT).time_zone
      assert_equal "America/New_York", period(OTHER_TENANT).time_zone
    end

    test "a run one second before the month end is still partial" do
      seed_month!

      result = roll_up!(now: month_end - 1.second)

      assert_equal false, result.complete
      assert_equal false, period.complete
    end

    test "a partial period becomes complete when re-run after the month ends" do
      seed_month!
      roll_up!(now: mid_month)
      assert_equal false, period.complete

      roll_up!(now: after_month)

      assert_equal true, period.complete
      assert_equal 1, with_tenant(TENANT) { Corvid::ApiCallRollupPeriod.count }
    end

    # --- never lose a count ----------------------------------------------

    test "a recount lower than a stored total raises CountDecreased and changes nothing" do
      seed_month!
      roll_up!(now: mid_month)
      with_tenant(TENANT) do
        Corvid::ApiCallRollup.find_by!(year: YEAR, month: MONTH, api_name: "pas", endpoint: "submit")
          .update_columns(total_calls: 99)
      end
      rollups_before = rollup_snapshot
      periods_before = period_snapshot

      assert_raises(Corvid::ApiCallRollupService::CountDecreased) { roll_up! }

      assert_equal rollups_before, rollup_snapshot
      assert_equal periods_before, period_snapshot
      assert_equal false, period.complete, "the period must not be flipped to complete on a refused recount"
    end

    test "a recount that would drop a stored key raises CountDecreased and changes nothing" do
      seed_month!
      roll_up!(now: mid_month)
      with_tenant(TENANT) do
        Corvid::ApiCallRollup.create!(year: YEAR, month: MONTH, api_name: "payer_to_payer", endpoint: "export", total_calls: 1)
      end
      rollups_before = rollup_snapshot
      periods_before = period_snapshot

      assert_raises(Corvid::ApiCallRollupService::CountDecreased) { roll_up! }

      assert_equal rollups_before, rollup_snapshot
      assert_equal periods_before, period_snapshot
    end

    test "source rows vanishing after a rollup is a decrease, not a zero" do
      seed_month!
      roll_up!(now: mid_month)
      rollups_before = rollup_snapshot
      periods_before = period_snapshot
      Corvid::ApiCallLog.unscoped.where(tenant_identifier: TENANT).delete_all

      assert_raises(Corvid::ApiCallRollupService::CountDecreased) { roll_up! }

      assert_equal rollups_before, rollup_snapshot
      assert_equal periods_before, period_snapshot
    end

    test "CountDecreased is an error class" do
      assert_operator Corvid::ApiCallRollupService::CountDecreased, :<, StandardError
    end

    # --- missing source is not zero --------------------------------------

    test "no source rows writes nothing and reports :no_source_rows" do
      result = roll_up!

      assert_equal :no_source_rows, result.status
      assert_nil result.complete, "a month with no source rows must not report completeness"
      assert_nil result.source_calls, "a month with no source rows must not report a count"
      assert_equal 0, all_rollup_rows
      assert_nil period
    end

    test "no source rows during a partial month still writes nothing" do
      result = roll_up!(now: mid_month)

      assert_equal :no_source_rows, result.status
      assert_nil result.complete
      assert_nil result.source_calls
      assert_equal 0, all_rollup_rows
    end

    test "no source rows for the tenant even when other tenants have rows writes nothing" do
      log!(OTHER_TENANT)

      result = roll_up!

      assert_equal :no_source_rows, result.status
      assert_nil result.complete
      assert_nil result.source_calls
      assert_equal 0, all_rollup_rows
    end

    test "monthly reports :not_rolled_up with nil totals after a no-source run" do
      roll_up!

      assert_equal(
        { status: :not_rolled_up, total_calls: nil, calls_by_endpoint: nil },
        Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH)
      )
    end

    # --- tenant isolation ---------------------------------------------------

    test "other tenants' rows are never counted" do
      seed_month!
      4.times { log!(OTHER_TENANT, api: "pas", endpoint: "submit") }
      log!(OTHER_TENANT, api: "pas", endpoint: "cancel")

      result = roll_up!

      assert_equal 6, result.source_calls
      assert_equal 3, rollup_tuples.find { |(a, e, _)| a == "pas" && e == "submit" }.last
      refute rollup_tuples.any? { |(_, e, _)| e == "cancel" }
      assert_equal 0, Corvid::ApiCallRollup.unscoped.where(tenant_identifier: OTHER_TENANT).count
      assert_equal 0, Corvid::ApiCallRollupPeriod.unscoped.where(tenant_identifier: OTHER_TENANT).count
      assert_equal [ TENANT ], Corvid::ApiCallRollup.unscoped.distinct.pluck(:tenant_identifier)
    end

    test "each tenant's rollup holds only its own counts" do
      seed_month!
      2.times { log!(OTHER_TENANT, api: "pas", endpoint: "submit") }

      roll_up!(TENANT)
      roll_up!(OTHER_TENANT)

      assert_equal 6, period(TENANT).source_calls
      assert_equal 2, period(OTHER_TENANT).source_calls
      assert_equal [ [ "pas", "submit", 2 ] ], rollup_tuples(OTHER_TENANT)
    end

    # --- month boundaries -------------------------------------------------

    test "includes the first and last second of the month and excludes neighbours" do
      log!(TENANT, endpoint: "submit", at: month_start)
      log!(TENANT, endpoint: "submit", at: month_end - 1.second)
      log!(TENANT, endpoint: "submit", at: month_start - 1.second)
      log!(TENANT, endpoint: "submit", at: month_end)

      result = roll_up!

      assert_equal 2, result.source_calls
      assert_equal [ [ "pas", "submit", 2 ] ], rollup_tuples
    end

    test "rows from the same month of another year are excluded" do
      log!(TENANT, at: Time.zone.local(YEAR, MONTH, 5))
      log!(TENANT, at: Time.zone.local(YEAR - 1, MONTH, 5))

      assert_equal 1, roll_up!.source_calls
    end

    test "december rolls over into the next year correctly" do
      log!(TENANT, at: Time.zone.local(2024, 12, 31, 23, 59, 59))
      log!(TENANT, at: Time.zone.local(2025, 1, 1))

      result = roll_up!(year: 2024, month: 12, now: after_month)

      assert_equal 1, result.source_calls
      assert_equal true, result.complete
    end

    # --- log table untouched ----------------------------------------------

    test "never deletes or modifies api call log rows" do
      seed_month!
      log!(OTHER_TENANT)
      log!(TENANT, at: Time.zone.local(YEAR, MONTH + 1, 2))
      before = log_snapshot

      roll_up!(now: mid_month)
      roll_up!
      roll_up!(OTHER_TENANT)

      assert_equal before, log_snapshot
    end

    # --- argument validation ----------------------------------------------

    test "month 0 raises ArgumentError and writes nothing" do
      seed_month!
      assert_raises(ArgumentError) { roll_up!(month: 0) }
      assert_equal 0, all_rollup_rows
    end

    test "month 13 raises ArgumentError and writes nothing" do
      seed_month!
      assert_raises(ArgumentError) { roll_up!(month: 13) }
      assert_equal 0, all_rollup_rows
    end

    test "non-numeric year or month raises ArgumentError and writes nothing" do
      seed_month!
      assert_raises(ArgumentError) { roll_up!(month: "march") }
      assert_raises(ArgumentError) { roll_up!(year: "twenty") }
      assert_equal 0, all_rollup_rows
    end

    test "zero-padded month strings are parsed as decimal" do
      log!(TENANT, at: Time.zone.local(YEAR, 8, 10, 9))
      log!(TENANT, at: Time.zone.local(YEAR, 10, 10, 9))
      2.times { log!(TENANT, at: Time.zone.local(YEAR, 10, 11, 9)) }
      later = Time.zone.local(YEAR + 1, 1, 2)

      august = roll_up!(month: "08", now: later)
      october = roll_up!(month: "010", now: later)

      assert_equal 1, august.source_calls
      assert_equal 1, period(month: 8).source_calls
      assert_equal 3, october.source_calls
      assert_equal 3, period(month: 10).source_calls
      assert_equal 3, Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: "010")[:total_calls]
    end

    test "a zero-padded year string is parsed as decimal" do
      seed_month!

      result = roll_up!(year: "0#{YEAR}")

      assert_equal :rolled_up, result.status
      assert_equal 6, result.source_calls
      assert_equal 6, period.source_calls
    end

    test "hex, underscored and word month strings raise ArgumentError and write nothing" do
      log!(TENANT, at: Time.zone.local(YEAR, 12, 10, 9))
      later = Time.zone.local(YEAR + 1, 6, 1)

      [ "0x0c", "1_2", "march" ].each do |bad|
        assert_raises(ArgumentError, "month #{bad.inspect}") { roll_up!(month: bad, now: later) }
      end
      assert_raises(ArgumentError) { roll_up!(year: "0x7e9", month: 12, now: later) }
      assert_raises(ArgumentError) { roll_up!(year: "2_025", month: 12, now: later) }
      assert_equal 0, all_rollup_rows
    end

    test "monthly rejects hex and underscored month strings" do
      [ "0x03", "0_3" ].each do |bad|
        assert_raises(ArgumentError, "month #{bad.inspect}") do
          Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: bad)
        end
      end
    end

    test "a month starting after now raises ArgumentError and writes nothing" do
      seed_month!
      assert_raises(ArgumentError) { roll_up!(now: month_start - 1.second) }
      assert_equal 0, all_rollup_rows
    end

    # --- tenant context ---------------------------------------------------

    test "works with no tenant context and leaves none set" do
      seed_month!
      Corvid::TenantContext.reset!

      result = roll_up!

      assert_equal 6, result.source_calls
      assert_nil Corvid::TenantContext.current_tenant_identifier
    end

    test "roll_up! inside another tenant's context raises CrossTenantAccessError and touches nothing" do
      seed_month!
      log!(OTHER_TENANT)

      statements = nil
      with_tenant(OTHER_TENANT) do
        statements = sql_during do
          assert_raises(Corvid::CrossTenantAccessError) { roll_up!(TENANT) }
        end
        assert_equal OTHER_TENANT, Corvid::TenantContext.current_tenant_identifier
      end

      assert_equal 0, all_rollup_rows, "nothing may be written for either tenant"
      assert_empty statements.grep(/pg_advisory_xact_lock|corvid_api_call_rollup|corvid_api_call_logs/),
        "a refused roll-up must not lock, read or write"
    end

    test "monthly inside another tenant's context raises CrossTenantAccessError and reads nothing" do
      seed_month!
      roll_up!

      statements = nil
      with_tenant(OTHER_TENANT) do
        statements = sql_during do
          assert_raises(Corvid::CrossTenantAccessError) do
            Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH)
          end
        end
        assert_equal OTHER_TENANT, Corvid::TenantContext.current_tenant_identifier
      end

      assert_empty statements.grep(/corvid_api_call_rollup/), "a refused monthly must not read rollups"
    end

    test "works inside the same tenant's context and leaves it set" do
      seed_month!

      with_tenant(TENANT) do
        result = roll_up!(TENANT)
        report = Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH)

        assert_equal :rolled_up, result.status
        assert_equal 6, result.source_calls
        assert_equal 6, report[:total_calls]
        assert_equal TENANT, Corvid::TenantContext.current_tenant_identifier
      end
      assert_nil Corvid::TenantContext.current_tenant_identifier
    end

    test "restores the caller's tenant context when it raises" do
      with_tenant(TENANT) do
        assert_raises(ArgumentError) { roll_up!(TENANT, month: 13) }
        assert_equal TENANT, Corvid::TenantContext.current_tenant_identifier
      end
      assert_nil Corvid::TenantContext.current_tenant_identifier

      seed_month!
      roll_up!(now: mid_month)
      with_tenant(TENANT) do
        Corvid::ApiCallRollup.find_by!(year: YEAR, month: MONTH, api_name: "pas", endpoint: "read")
          .update_columns(total_calls: 50)
      end
      with_tenant(TENANT) do
        assert_raises(Corvid::ApiCallRollupService::CountDecreased) { roll_up!(TENANT) }
        assert_equal TENANT, Corvid::TenantContext.current_tenant_identifier
      end
      assert_raises(Corvid::ApiCallRollupService::CountDecreased) { roll_up!(TENANT) }
      assert_nil Corvid::TenantContext.current_tenant_identifier
    end

    test "roll_up! refuses a tenant that is not a clean non-blank String and writes nothing" do
      seed_month!

      BAD_TENANTS.each do |bad|
        assert_raises(ArgumentError, "tenant #{bad.inspect}") { roll_up!(bad) }
      end

      assert_equal 0, all_rollup_rows
      assert_nil Corvid::TenantContext.current_tenant_identifier
    end

    test "monthly refuses a tenant that is not a clean non-blank String" do
      seed_month!
      roll_up!

      BAD_TENANTS.each do |bad|
        assert_raises(ArgumentError, "tenant #{bad.inspect}") do
          Corvid::ApiCallRollupService.monthly(tenant: bad, year: YEAR, month: MONTH)
        end
      end
      assert_nil Corvid::TenantContext.current_tenant_identifier
    end

    # --- query cache --------------------------------------------------------

    test "the advisory lock is never served from the query cache, with no source rows" do
      payloads = lock_payloads do
        ActiveRecord::Base.cache do
          roll_up!
          roll_up!
        end
      end

      assert_operator payloads.size, :>=, 2, "each roll_up! must issue the advisory lock"
      payloads.each { |p| refute p[:cached], "advisory lock served from the query cache" }
    end

    test "the advisory lock is never served from the query cache, with source rows" do
      seed_month!

      payloads = lock_payloads do
        ActiveRecord::Base.cache do
          roll_up!(now: mid_month)
          roll_up!
        end
      end

      assert_operator payloads.size, :>=, 2, "each roll_up! must issue the advisory lock"
      payloads.each { |p| refute p[:cached], "advisory lock served from the query cache" }
    end

    # --- future guard and DST -----------------------------------------------

    test "the future guard uses the effective now, not a caller-supplied future now" do
      travel_to Time.zone.local(2026, 12, 19, 12) do
        log!(TENANT, at: Time.zone.local(2027, 1, 10, 9))

        assert_raises(ArgumentError) do
          roll_up!(year: 2027, month: 1, now: Time.zone.local(2027, 2, 15))
        end

        assert_equal 0, all_rollup_rows
        assert_nil period(year: 2027, month: 1)
      end
    end

    test "a month boundary after a DST gap is the next month's local midnight" do
      Time.use_zone("America/Asuncion") do
        log!(TENANT, endpoint: "late_sep", at: Time.zone.local(2023, 9, 30, 23, 30))
        log!(TENANT, endpoint: "oct_first", at: Time.zone.local(2023, 10, 1))
        log!(TENANT, endpoint: "oct_last", at: Time.zone.local(2023, 10, 31, 23, 59, 59))
        log!(TENANT, endpoint: "nov_early", at: Time.zone.local(2023, 11, 1, 0, 30))
        later = Time.zone.local(2024, 2, 1)

        september = roll_up!(year: 2023, month: 9, now: later)
        october = roll_up!(year: 2023, month: 10, now: later)
        november = roll_up!(year: 2023, month: 11, now: later)

        assert_equal 1, september.source_calls
        assert_equal 2, october.source_calls
        assert_equal 1, november.source_calls
        assert_equal [ [ "pas", "late_sep", 1 ] ], rollup_tuples(year: 2023, month: 9)
        assert_equal [ [ "pas", "oct_first", 1 ], [ "pas", "oct_last", 1 ] ], rollup_tuples(year: 2023, month: 10)
        assert_equal [ [ "pas", "nov_early", 1 ] ], rollup_tuples(year: 2023, month: 11)
      end
    end

    test "complete monthly totals add up to annual_report across a DST gap" do
      Time.use_zone("America/Asuncion") do
        (1..12).each do |m|
          log!(TENANT, endpoint: "first", at: Time.zone.local(2023, m, 1, 0, 30))
          log!(TENANT, endpoint: "mid", at: Time.zone.local(2023, m, 15, 12))
        end
        later = Time.zone.local(2024, 1, 3)

        travel_to Time.zone.local(2026, 12, 19, 12) do
          (1..12).each { |m| roll_up!(year: 2023, month: m, now: later) }
        end

        reports = (1..12).map { |m| Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: 2023, month: m) }
        reports.each_with_index { |r, i| assert_equal :complete, r[:status], "month #{i + 1}" }
        reports.each_with_index { |r, i| assert_equal 2, r[:total_calls], "month #{i + 1}" }

        annual = Corvid::ApiMetricsService.annual_report(tenant: TENANT, year: 2023)[:total_calls]
        assert_equal 24, annual
        assert_equal annual, reports.sum { |r| r[:total_calls] }
      end
    end

    # --- monthly ------------------------------------------------------------

    test "monthly reports :not_rolled_up with nil totals when never rolled up, even with source rows" do
      seed_month!

      report = Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH)

      assert_equal({ status: :not_rolled_up, total_calls: nil, calls_by_endpoint: nil }, report)
    end

    test "monthly reports :partial for an incomplete period" do
      seed_month!
      roll_up!(now: mid_month)

      report = Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH)

      assert_equal :partial, report[:status]
      assert_equal 6, report[:total_calls]
      assert_equal({ "submit" => 3, "read" => 3 }, report[:calls_by_endpoint])
    end

    test "monthly reports :complete with summed totals across apis" do
      seed_month!
      roll_up!

      report = Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH)

      assert_equal(
        { status: :complete, total_calls: 6, calls_by_endpoint: { "submit" => 3, "read" => 3 } },
        report
      )
    end

    test "monthly filters to one api when given" do
      seed_month!
      roll_up!

      report = Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH, api: "pas")

      assert_equal :complete, report[:status]
      assert_equal 5, report[:total_calls]
      assert_equal({ "submit" => 3, "read" => 2 }, report[:calls_by_endpoint])
    end

    test "monthly for an api with no calls in a rolled-up month reports zero, not nil" do
      seed_month!
      roll_up!

      report = Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH, api: "payer_to_payer")

      assert_equal :complete, report[:status]
      assert_equal 0, report[:total_calls]
      assert_equal({}, report[:calls_by_endpoint])
    end

    test "monthly with an unknown api raises ArgumentError" do
      seed_month!
      roll_up!

      [ "bogus", "PAS", "" ].each do |bad|
        assert_raises(ArgumentError, "api #{bad.inspect}") do
          Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH, api: bad)
        end
      end
    end

    test "monthly with an unknown api raises ArgumentError even when the month was never rolled up" do
      assert_raises(ArgumentError) do
        Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH, api: "bogus")
      end
    end

    test "monthly total_calls always equals the sum of calls_by_endpoint" do
      seed_month!
      log!(TENANT, api: "provider_access", endpoint: "read")
      roll_up!(now: mid_month)

      [ nil, *Corvid::ApiCallLog::API_NAMES ].each do |api|
        report = Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH, api: api)
        assert_equal report[:calls_by_endpoint].values.sum, report[:total_calls], "api #{api.inspect}"
      end
    end

    test "monthly only reads the requested tenant and month" do
      seed_month!
      log!(TENANT, at: Time.zone.local(YEAR, MONTH + 1, 3))
      2.times { log!(OTHER_TENANT) }
      roll_up!
      roll_up!(month: MONTH + 1)
      roll_up!(OTHER_TENANT)

      report = Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH)

      assert_equal 6, report[:total_calls]
    end

    test "monthly works with no tenant context and leaves none set" do
      seed_month!
      roll_up!
      Corvid::TenantContext.reset!

      report = Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: MONTH)

      assert_equal 6, report[:total_calls]
      assert_nil Corvid::TenantContext.current_tenant_identifier
    end

    test "complete monthly totals for a year add up to annual_report total_calls" do
      (1..12).each { |m| (m % 3 + 1).times { log!(TENANT, at: Time.zone.local(YEAR, m, 7)) } }
      (1..12).each { |m| roll_up!(month: m, now: Time.zone.local(YEAR + 1, 1, 2)) }

      monthly_sum = (1..12).sum do |m|
        Corvid::ApiCallRollupService.monthly(tenant: TENANT, year: YEAR, month: m)[:total_calls]
      end

      assert_equal Corvid::ApiMetricsService.annual_report(tenant: TENANT, year: YEAR)[:total_calls], monthly_sum
    end
  end
end
