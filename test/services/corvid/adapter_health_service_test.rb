# frozen_string_literal: true

require "test_helper"

class Corvid::AdapterHealthServiceTest < ActiveSupport::TestCase
  TENANT = "tenant-a"
  OTHER_TENANT = "tenant-b"
  AMBIENT_TENANT = "tenant-ambient"

  FROZEN_NOW = Time.zone.parse("2025-06-15 12:00:00 UTC")

  CONNECTION_KEYS = %i[
    transaction_type
    status
    last_success_at
    completed_24h
    failed_24h
    pending_24h
    pending_outstanding
    error_rate_24h
    average_latency_ms
    latency_available
  ].freeze

  SECRET_ATTRS = {
    patient: "pt-synth-999",
    reference: "https://user:synthetic-pass@edi.example.test/x",
    request_token: "tok-synth-req",
    response_token: "tok-synth-resp",
    error: "SYNTH-SECRET-err-123"
  }.freeze

  setup do
    @saved_edi_adapter = Corvid.configuration.edi_adapter
    Corvid.configuration.edi_adapter = nil
    Corvid::TenantContext.reset!
  end

  teardown do
    Corvid.configuration.edi_adapter = @saved_edi_adapter
    Corvid::TenantContext.reset!
  end

  # -- tenant guards ---------------------------------------------------------

  test "connection_health raises MissingTenantContextError for nil tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      connection_health(tenant: nil)
    end
  end

  test "connection_health raises MissingTenantContextError for blank tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      connection_health(tenant: "")
    end
  end

  test "connection_health raises MissingTenantContextError for whitespace tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      connection_health(tenant: "  ")
    end
  end

  test "connection_health raises CrossTenantAccessError when ambient tenant conflicts" do
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    assert_raises(Corvid::CrossTenantAccessError) do
      connection_health(tenant: TENANT)
    end
  end

  test "connection_health with conflicting ambient tenant runs no corvid_billing_transactions query" do
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    sql = capture_sql do
      assert_raises(Corvid::CrossTenantAccessError) do
        connection_health(tenant: TENANT)
      end
    end
    refute sql.any? { |statement| statement.include?("corvid_billing_transactions") }
  end

  [ "tenant-a ", :"tenant-a" ].each do |near_miss_tenant|
    test "connection_health raises CrossTenantAccessError for near-miss ambient tenant vs #{near_miss_tenant.inspect}" do
      Corvid::TenantContext.current_tenant_identifier = TENANT
      assert_raises(Corvid::CrossTenantAccessError) do
        connection_health(tenant: near_miss_tenant)
      end
    end
  end

  test "connection_health allows matching ambient tenant" do
    Corvid::TenantContext.current_tenant_identifier = TENANT
    assert_nothing_raised do
      connection_health(tenant: TENANT)
    end
  end

  test "connection_health with no ambient tenant succeeds and leaves context nil" do
    assert_nil Corvid::TenantContext.current_tenant_identifier
    travel_to(FROZEN_NOW) do
      connection_health(tenant: TENANT)
    end
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  test "connection_health raises ArgumentError for array tenant with no ambient tenant and runs no query" do
    assert_rejects_non_string_tenant([ "tenant-a", "tenant-b" ])
  end

  test "connection_health raises ArgumentError for range tenant with no ambient tenant and runs no query" do
    assert_rejects_non_string_tenant("tenant-a".."tenant-b")
  end

  test "connection_health raises ArgumentError for symbol tenant with no ambient tenant and runs no query" do
    assert_rejects_non_string_tenant(:"tenant-a")
  end

  # -- top-level contract ----------------------------------------------------

  test "connection_health returns top-level keys and frozen generated_at" do
    travel_to(FROZEN_NOW) do
      result = connection_health(tenant: TENANT)
      assert_equal TENANT, result[:tenant]
      assert_equal FROZEN_NOW, result[:generated_at]
      assert_equal 24, result[:window_hours]
      assert result.key?(:edi_adapter)
      assert result.key?(:connections)
    end
  end

  test "connection_health result has exactly the expected top-level keys" do
    result = connection_health(tenant: TENANT)
    assert_equal %i[connections edi_adapter generated_at payer_enrollment tenant window_hours].sort,
                 result.keys.sort
  end

  test "connection_health edi_adapter matches EligibilityDashboardService when not configured" do
    expected = Corvid::EligibilityDashboardService.adapter_status(tenant: TENANT)
    result = connection_health(tenant: TENANT)
    assert_equal expected, result[:edi_adapter]
    assert_equal "not_configured", result[:edi_adapter][:status]
  end

  test "connection_health edi_adapter matches EligibilityDashboardService when configured" do
    Corvid.configuration.edi_adapter = Corvid::Adapters::MockAdapter.new
    expected = Corvid::EligibilityDashboardService.adapter_status(tenant: TENANT)
    result = connection_health(tenant: TENANT)
    assert_equal expected, result[:edi_adapter]
    assert_equal "unknown", result[:edi_adapter][:status]
    assert_equal true, result[:edi_adapter][:configured]
  end

  test "connection_health connections include every BillingTransaction transaction type" do
    result = connection_health(tenant: TENANT)
    assert_equal Corvid::BillingTransaction::TRANSACTION_TYPES.sort,
                 result[:connections].keys.sort
  end

  test "connection_health empty tenant has unknown status on every connection with nil error rate" do
    travel_to(FROZEN_NOW) do
      result = connection_health(tenant: TENANT)
      Corvid::BillingTransaction::TRANSACTION_TYPES.each do |type|
        conn = result[:connections][type]
        assert_equal CONNECTION_KEYS.sort, conn.keys.sort, "keys for #{type}"
        assert_equal type, conn[:transaction_type]
        assert_equal "unknown", conn[:status]
        assert_nil conn[:last_success_at]
        assert_equal 0, conn[:completed_24h]
        assert_equal 0, conn[:failed_24h]
        assert_equal 0, conn[:pending_24h]
        assert_equal 0, conn[:pending_outstanding]
        assert_nil conn[:error_rate_24h]
        assert_nil conn[:average_latency_ms]
        assert_equal false, conn[:latency_available]
      end
    end
  end

  # -- status branches -------------------------------------------------------

  test "connection_health status up when completed in window and zero failures" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "eligibility", status: "completed", at: FROZEN_NOW - 1.hour)
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal "up", conn[:status]
      assert_equal 1, conn[:completed_24h]
      assert_equal 0, conn[:failed_24h]
      assert_equal 0.0, conn[:error_rate_24h]
    end
  end

  test "connection_health status unknown when no finished transactions in window despite old success" do
    travel_to(FROZEN_NOW) do
      older = record_tx(tenant: TENANT, type: "claim", status: "completed", at: FROZEN_NOW - 48.hours)
      conn = connection_health(tenant: TENANT)[:connections]["claim"]
      assert_equal "unknown", conn[:status]
      assert_equal 0, conn[:completed_24h]
      assert_equal 0, conn[:failed_24h]
      assert_nil conn[:error_rate_24h]
      assert_equal older.created_at, conn[:last_success_at]
    end
  end

  test "connection_health status unknown when only pending rows in window" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "claim_status", status: "pending", at: FROZEN_NOW - 2.hours)
      conn = connection_health(tenant: TENANT)[:connections]["claim_status"]
      assert_equal "unknown", conn[:status]
      assert_equal 0, conn[:completed_24h]
      assert_equal 0, conn[:failed_24h]
      assert_equal 1, conn[:pending_24h]
      assert_nil conn[:error_rate_24h]
    end
  end

  test "connection_health status down when failures only in window" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "remittance", status: "failed", at: FROZEN_NOW - 3.hours)
      conn = connection_health(tenant: TENANT)[:connections]["remittance"]
      assert_equal "down", conn[:status]
      assert_equal 0, conn[:completed_24h]
      assert_equal 1, conn[:failed_24h]
      assert_equal 1.0, conn[:error_rate_24h]
    end
  end

  test "connection_health status degraded when both completed and failed in window" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "payment", status: "completed", at: FROZEN_NOW - 1.hour)
      record_tx(tenant: TENANT, type: "payment", status: "completed", at: FROZEN_NOW - 2.hours)
      record_tx(tenant: TENANT, type: "payment", status: "failed", at: FROZEN_NOW - 30.minutes)
      conn = connection_health(tenant: TENANT)[:connections]["payment"]
      assert_equal "degraded", conn[:status]
      assert_equal 2, conn[:completed_24h]
      assert_equal 1, conn[:failed_24h]
      assert_in_delta 0.3333, conn[:error_rate_24h], 0.00005
    end
  end

  test "connection_health status degraded not up when completed in window with pending backlog" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "payment", status: "completed", at: FROZEN_NOW - 1.hour)
      record_tx(tenant: TENANT, type: "payment", status: "pending", at: FROZEN_NOW - 2.hours)
      conn = connection_health(tenant: TENANT)[:connections]["payment"]
      assert_equal "degraded", conn[:status]
      assert_equal 1, conn[:completed_24h]
      assert_equal 0, conn[:failed_24h]
      assert_equal 1, conn[:pending_24h]
      assert_equal 0.0, conn[:error_rate_24h]
    end
  end

  test "connection_health status down when failed in window with pending backlog" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "remittance", status: "failed", at: FROZEN_NOW - 1.hour)
      record_tx(tenant: TENANT, type: "remittance", status: "pending", at: FROZEN_NOW - 2.hours)
      conn = connection_health(tenant: TENANT)[:connections]["remittance"]
      assert_equal "down", conn[:status]
      assert_equal 0, conn[:completed_24h]
      assert_equal 1, conn[:failed_24h]
      assert_equal 1, conn[:pending_24h]
    end
  end

  # -- last_success_at -------------------------------------------------------

  test "connection_health last_success_at is newest completed of any age for type" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "eligibility", status: "completed", at: FROZEN_NOW - 10.days)
      newer = record_tx(tenant: TENANT, type: "eligibility", status: "completed", at: FROZEN_NOW - 5.days)
      record_tx(tenant: TENANT, type: "eligibility", status: "failed", at: FROZEN_NOW - 4.days)
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal newer.created_at, conn[:last_success_at]
    end
  end

  test "connection_health last_success_at ignores other tenant completed rows" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: OTHER_TENANT, type: "eligibility", status: "completed", at: FROZEN_NOW - 1.hour)
      mine = record_tx(tenant: TENANT, type: "eligibility", status: "completed", at: FROZEN_NOW - 2.hours)
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal mine.created_at, conn[:last_success_at]
    end
  end

  # -- 24h window ------------------------------------------------------------

  test "connection_health includes row at window start and excludes row just before" do
    travel_to(FROZEN_NOW) do
      window_start = FROZEN_NOW - 24.hours
      record_tx(tenant: TENANT, type: "claim", status: "completed", at: window_start)
      record_tx(tenant: TENANT, type: "claim", status: "completed", at: window_start - 1.second)
      conn = connection_health(tenant: TENANT)[:connections]["claim"]
      assert_equal 1, conn[:completed_24h]
    end
  end

  test "counts a future-stamped failed row (errs toward worse)" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "claim", status: "failed", at: FROZEN_NOW + 1.hour)
      conn = connection_health(tenant: TENANT)[:connections]["claim"]
      assert_equal 1, conn[:failed_24h]
      assert_equal "down", conn[:status]
      assert_equal 1.0, conn[:error_rate_24h]
    end
  end

  test "connection_health status degraded when failed row finishes after now" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "claim", status: "completed", at: FROZEN_NOW - 1.hour)
      record_tx(
        tenant: TENANT,
        type: "claim",
        status: "failed",
        at: FROZEN_NOW - 1.hour,
        updated_at: FROZEN_NOW + 2.seconds
      )
      conn = connection_health(tenant: TENANT)[:connections]["claim"]
      assert_equal 1, conn[:failed_24h]
      assert_equal 1, conn[:completed_24h]
      assert_equal "degraded", conn[:status]
    end
  end

  test "connection_health issues one corvid_billing_transactions aggregate query" do
    travel_to(FROZEN_NOW) do
      sql = capture_sql { connection_health(tenant: TENANT) }
      billing_sql = sql.select { |statement| statement.include?("corvid_billing_transactions") }
      assert_equal 1, billing_sql.size
    end
  end

  test "connection_health aggregate counts ignore caller BillingTransaction scoping" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "payment", status: "completed", at: FROZEN_NOW - 1.hour)
      record_tx(tenant: TENANT, type: "payment", status: "failed", at: FROZEN_NOW - 1.hour)
      conn = nil
      Corvid::TenantContext.with_tenant(TENANT) do
        Corvid::BillingTransaction.successful.scoping do
          conn = connection_health(tenant: TENANT)[:connections]["payment"]
        end
      end
      assert_equal 1, conn[:failed_24h]
      assert_equal 1, conn[:completed_24h]
      assert_equal "degraded", conn[:status]
    end
  end

  test "connection_health excludes completed row with future updated_at from window and last_success_at" do
    travel_to(FROZEN_NOW) do
      record_tx(
        tenant: TENANT,
        type: "eligibility",
        status: "completed",
        at: FROZEN_NOW - 1.hour,
        updated_at: FROZEN_NOW + 1.hour
      )
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal 0, conn[:completed_24h]
      assert_nil conn[:last_success_at]
    end
  end

  test "connection_health excludes completed row with future created_at from window and last_success_at" do
    travel_to(FROZEN_NOW) do
      record_tx(
        tenant: TENANT,
        type: "eligibility",
        status: "completed",
        at: FROZEN_NOW + 1.hour,
        updated_at: FROZEN_NOW - 1.hour
      )
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal 0, conn[:completed_24h]
      assert_nil conn[:last_success_at]
    end
  end

  test "connection_health pending_outstanding without pending_24h when created before window" do
    travel_to(FROZEN_NOW) do
      record_tx(
        tenant: TENANT,
        type: "claim_status",
        status: "pending",
        at: FROZEN_NOW - 30.hours,
        updated_at: FROZEN_NOW - 1.hour
      )
      conn = connection_health(tenant: TENANT)[:connections]["claim_status"]
      assert_equal 0, conn[:pending_24h]
      assert_equal 1, conn[:pending_outstanding]
    end
  end

  test "connection_health excludes future completed row from window counts and last_success_at" do
    travel_to(FROZEN_NOW) do
      future = FROZEN_NOW + 1.hour
      record_tx(tenant: TENANT, type: "eligibility", status: "completed", at: future, updated_at: future)
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal 0, conn[:completed_24h]
      assert_nil conn[:last_success_at]
      assert_equal "unknown", conn[:status]
    end
  end

  test "connection_health counts failed in window by finish updated_at not pending created_at" do
    travel_to(FROZEN_NOW) do
      tx = record_tx(tenant: TENANT, type: "eligibility", status: "pending", at: FROZEN_NOW - 30.hours)
      finish_at = FROZEN_NOW - 1.minute
      Corvid::TenantContext.with_tenant(TENANT) { tx.reload.mark_error!("synthetic") }
      tx.update_columns(updated_at: finish_at)
      tx.reload
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal "down", conn[:status]
      assert_equal 0, conn[:completed_24h]
      assert_equal 1, conn[:failed_24h]
    end
  end

  test "connection_health does not count late success on old created_at; last_success_at uses created_at" do
    travel_to(FROZEN_NOW) do
      tx = record_tx(tenant: TENANT, type: "eligibility", status: "pending", at: FROZEN_NOW - 30.hours)
      finish_at = FROZEN_NOW - 1.minute
      Corvid::TenantContext.with_tenant(TENANT) { tx.reload.mark_success! }
      tx.update_columns(updated_at: finish_at)
      tx.reload
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal "unknown", conn[:status]
      assert_equal 0, conn[:completed_24h]
      assert_equal 0, conn[:pending_outstanding]
      assert_equal tx.created_at, conn[:last_success_at]
    end
  end

  test "connection_health late update on completed row does not inflate completed_24h or move last_success_at" do
    travel_to(FROZEN_NOW) do
      created_at = FROZEN_NOW - 40.days
      tx = record_tx(tenant: TENANT, type: "eligibility", status: "completed", at: created_at)
      Corvid::TenantContext.with_tenant(TENANT) { tx.reload.update!(facility_identifier: "fac-synth-1") }
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal 0, conn[:completed_24h]
      assert_equal "unknown", conn[:status]
      assert_equal tx.created_at, conn[:last_success_at]
    end
  end

  test "connection_health touch on old failed row keeps failure in failed_24h window" do
    travel_to(FROZEN_NOW) do
      created_at = FROZEN_NOW - 40.days
      tx = record_tx(tenant: TENANT, type: "eligibility", status: "failed", at: created_at)
      Corvid::TenantContext.with_tenant(TENANT) { tx.reload.touch }
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_equal 1, conn[:failed_24h]
      assert_equal "down", conn[:status]
    end
  end

  test "connection_health status degraded when old pending outstanding despite recent success" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "payment", status: "completed", at: FROZEN_NOW - 1.hour)
      3.times { record_tx(tenant: TENANT, type: "payment", status: "pending", at: FROZEN_NOW - 3.days) }
      conn = connection_health(tenant: TENANT)[:connections]["payment"]
      assert_equal "degraded", conn[:status]
      assert_equal 1, conn[:completed_24h]
      assert_equal 0, conn[:pending_24h]
      assert_equal 3, conn[:pending_outstanding]
    end
  end

  test "connection_health excludes future pending from pending_24h and pending_outstanding" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "claim", status: "pending", at: FROZEN_NOW + 1.hour)
      conn = connection_health(tenant: TENANT)[:connections]["claim"]
      assert_equal 0, conn[:pending_24h]
      assert_equal 0, conn[:pending_outstanding]
    end
  end

  test "connection_health counts completed row created exactly at now" do
    travel_to(FROZEN_NOW) do
      tx = record_tx(tenant: TENANT, type: "claim", status: "completed", at: FROZEN_NOW)
      conn = connection_health(tenant: TENANT)[:connections]["claim"]
      assert_equal 1, conn[:completed_24h]
      assert_equal tx.created_at, conn[:last_success_at]
      assert_equal "up", conn[:status]
    end
  end

  test "connection_health excludes completed row whose created_at is before the window" do
    travel_to(FROZEN_NOW) do
      outside = FROZEN_NOW - 30.hours
      tx = record_tx(tenant: TENANT, type: "claim", status: "completed", at: outside)
      conn = connection_health(tenant: TENANT)[:connections]["claim"]
      assert_equal 0, conn[:completed_24h]
      assert_equal "unknown", conn[:status]
      assert_equal tx.created_at, conn[:last_success_at]
    end
  end

  test "connection_health window counts do not include other tenant rows" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: OTHER_TENANT, type: "payment", status: "completed", at: FROZEN_NOW - 1.hour)
      record_tx(tenant: OTHER_TENANT, type: "payment", status: "failed", at: FROZEN_NOW - 1.hour)
      record_tx(tenant: TENANT, type: "payment", status: "completed", at: FROZEN_NOW - 1.hour)
      conn = connection_health(tenant: TENANT)[:connections]["payment"]
      assert_equal 1, conn[:completed_24h]
      assert_equal 0, conn[:failed_24h]
    end
  end

  # -- error_rate_24h --------------------------------------------------------

  test "connection_health error_rate_24h is nil not zero when no finished volume" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "remittance", status: "pending", at: FROZEN_NOW - 1.hour)
      conn = connection_health(tenant: TENANT)[:connections]["remittance"]
      assert_nil conn[:error_rate_24h]
    end
  end

  test "connection_health error_rate_24h rounds to four decimal places" do
    travel_to(FROZEN_NOW) do
      7.times { record_tx(tenant: TENANT, type: "claim_status", status: "completed", at: FROZEN_NOW - 1.hour) }
      3.times { record_tx(tenant: TENANT, type: "claim_status", status: "failed", at: FROZEN_NOW - 2.hours) }
      conn = connection_health(tenant: TENANT)[:connections]["claim_status"]
      assert_equal 0.3, conn[:error_rate_24h]
    end
  end

  # -- latency placeholder ---------------------------------------------------

  test "connection_health never reports latency numbers before column exists" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "eligibility", status: "completed", at: FROZEN_NOW - 1.minute)
      conn = connection_health(tenant: TENANT)[:connections]["eligibility"]
      assert_nil conn[:average_latency_ms]
      assert_equal false, conn[:latency_available]
    end
  end

  # -- no leakage ------------------------------------------------------------

  test "connection_health omits secret fields from inspect and to_json" do
    travel_to(FROZEN_NOW) do
      record_tx(tenant: TENANT, type: "eligibility", status: "failed", at: FROZEN_NOW - 1.hour, with_secrets: true)
      result = connection_health(tenant: TENANT)
      serialized = "#{result.inspect}#{result.to_json}"
      SECRET_ATTRS.each_value do |secret|
        refute_includes serialized, secret, "leaked #{secret}"
      end
    end
  end

  test "connection_health leaves ambient tenant nil after query failure when none was set" do
    assert_nil Corvid::TenantContext.current_tenant_identifier
    Corvid::BillingTransaction.stub(:unscoped, ->(*) { raise StandardError, "synthetic" }) do
      assert_raises(StandardError) do
        connection_health(tenant: TENANT)
      end
    end
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  private

  def connection_health(tenant:)
    Corvid::AdapterHealthService.connection_health(tenant: tenant)
  end

  def assert_rejects_non_string_tenant(tenant_value)
    assert_nil Corvid::TenantContext.current_tenant_identifier
    sql = capture_sql do
      assert_raises(ArgumentError) do
        connection_health(tenant: tenant_value)
      end
    end
    assert_empty sql
    assert_nil Corvid::TenantContext.current_tenant_identifier
  end

  def capture_sql
    statements = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql]
      statements << sql if sql
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      yield
    end

    statements
  end

  def record_tx(tenant:, type:, status:, at:, updated_at: nil, with_secrets: true)
    secrets = with_secrets ? SECRET_ATTRS : {}
    stamp_updated_at = updated_at || at
    Corvid::TenantContext.with_tenant(tenant) do
      tx = Corvid::BillingTransaction.log_transaction!(
        **{
          tenant: tenant,
          type: type,
          direction: "outbound",
          status: status,
          patient: secrets[:patient],
          reference: secrets[:reference],
          request_token: secrets[:request_token],
          response_token: secrets[:response_token],
          error: status == "failed" ? secrets[:error] : nil
        }.compact
      )
      tx.update_columns(created_at: at, updated_at: stamp_updated_at)
      tx.reload
    end
  end
end
