# frozen_string_literal: true

require "test_helper"

# corvid#122 (slice 1): record CSC and 105(l) lease costs and summarise a reporting period.
class Corvid::IsdeaaCostServiceTest < ActiveSupport::TestCase
  TENANT = "tnt_122"
  OTHER_TENANT = "tnt_122_other"
  AMBIENT_TENANT = "tnt_122_ambient"
  FAC_A = "fac_122_a"
  FAC_B = "fac_122_b"
  PRG_A = "prg_122_a"
  PRG_B = "prg_122_b"
  STAFF = "staff_122_1"

  SUMMARY_START = Date.new(2026, 1, 1)
  SUMMARY_END = Date.new(2026, 3, 31)
  JAN_START = Date.new(2026, 1, 1)
  JAN_END = Date.new(2026, 1, 31)

  SECRET_NOTE = "SECRET_NOTE_syn_122_x"
  SECRET_STAFF = "SECRET_STAFF_syn_122_x"

  FORBIDDEN_SUMMARY_KEYS = %w[
    rate percentage entitlement reimbursement indirect_cost proration
  ].freeze

  setup do
    Corvid::TenantContext.reset!
  end

  teardown do
    Corvid::TenantContext.reset!
  end

  # -- record_entry! --------------------------------------------------------

  test "record_entry! creates a csc row under the given tenant" do
    entry = record_entry!(
      tenant: TENANT,
      cost_type: "csc",
      program_identifier: PRG_A,
      period_start: JAN_START,
      period_end: JAN_END,
      amount_cents: 500,
      source_note: "service note",
      recorded_by_identifier: STAFF
    )

    assert entry.persisted?
    assert_equal TENANT, entry.tenant_identifier
    assert_equal "csc", entry.cost_type
    assert_equal PRG_A, entry.program_identifier
    assert_equal 500, entry.amount_cents
  end

  test "record_entry! raises RecordInvalid on a bad entry" do
    assert_raises(ActiveRecord::RecordInvalid) do
      record_entry!(
        tenant: TENANT,
        cost_type: "csc",
        program_identifier: nil,
        period_start: JAN_START,
        period_end: JAN_END,
        amount_cents: 1,
        source_note: "bad",
        recorded_by_identifier: STAFF
      )
    end
  end

  # -- tenant guards (record_entry!) ----------------------------------------

  test "record_entry! raises MissingTenantContextError for nil tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      record_entry!(
        tenant: nil,
        cost_type: "csc",
        program_identifier: PRG_A,
        period_start: JAN_START,
        period_end: JAN_END,
        amount_cents: 1,
        source_note: "n",
        recorded_by_identifier: STAFF
      )
    end
  end

  test "record_entry! raises MissingTenantContextError for blank tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      record_entry!(tenant: "", cost_type: "csc", program_identifier: PRG_A,
                    period_start: JAN_START, period_end: JAN_END, amount_cents: 1,
                    source_note: "n", recorded_by_identifier: STAFF)
    end
  end

  test "record_entry! raises MissingTenantContextError for whitespace tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      record_entry!(tenant: "  \t ", cost_type: "csc", program_identifier: PRG_A,
                    period_start: JAN_START, period_end: JAN_END, amount_cents: 1,
                    source_note: "n", recorded_by_identifier: STAFF)
    end
  end

  test "record_entry! raises CrossTenantAccessError when ambient tenant conflicts" do
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    assert_raises(Corvid::CrossTenantAccessError) do
      record_entry!(tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
                    period_start: JAN_START, period_end: JAN_END, amount_cents: 1,
                    source_note: "n", recorded_by_identifier: STAFF)
    end
  end

  test "record_entry! with conflicting ambient tenant runs no isdeaa cost query" do
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    sql = capture_sql do
      assert_raises(Corvid::CrossTenantAccessError) do
        record_entry!(tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
                      period_start: JAN_START, period_end: JAN_END, amount_cents: 1,
                      source_note: "n", recorded_by_identifier: STAFF)
      end
    end
    refute sql.any? { |statement| statement.include?("corvid_isdeaa_cost_entries") }
  end

  test "record_entry! raises ArgumentError for non-String tenant with no ambient tenant" do
    entry_kwargs = {
      cost_type: "csc",
      program_identifier: PRG_A,
      period_start: JAN_START,
      period_end: JAN_END,
      amount_cents: 1,
      source_note: "n",
      recorded_by_identifier: STAFF
    }
    assert_rejects_non_string_tenant(:record_entry!, **entry_kwargs, tenant: :tnt_122)
    assert_rejects_non_string_tenant(:record_entry!, **entry_kwargs, tenant: [ TENANT ])
  end

  test "record_entry! raises ArgumentError for a tenant string with surrounding whitespace" do
    assert_raises(ArgumentError) do
      record_entry!(**record_entry_kwargs, tenant: "#{TENANT} ")
    end
  end

  test "record_entry! with padded tenant runs no isdeaa cost query" do
    sql = capture_sql do
      assert_raises(ArgumentError) do
        record_entry!(**record_entry_kwargs, tenant: " #{TENANT} ")
      end
    end
    refute sql.any? { |statement| statement.include?("corvid_isdeaa_cost_entries") }
  end

  # -- record_entry! keyword contract ---------------------------------------

  test "record_entry! rejects unknown keywords and writes no row" do
    start_count = Corvid::IsdeaaCostEntry.unscoped.count
    {
      id: 1,
      created_at: Time.current,
      updated_at: Time.current,
      tenant_identifier: OTHER_TENANT
    }.each do |forbidden, value|
      assert_raises(ArgumentError) do
        record_entry!(tenant: TENANT, **record_entry_kwargs, forbidden => value)
      end
      assert_equal start_count, Corvid::IsdeaaCostEntry.unscoped.count
    end
  end

  test "record_entry! requires amount_cents as an explicit keyword" do
    start_count = Corvid::IsdeaaCostEntry.unscoped.count
    assert_raises(ArgumentError) do
      record_entry!(
        tenant: TENANT,
        cost_type: "csc",
        program_identifier: PRG_A,
        period_start: JAN_START,
        period_end: JAN_END,
        source_note: "n",
        recorded_by_identifier: STAFF
      )
    end
    assert_equal start_count, Corvid::IsdeaaCostEntry.unscoped.count
  end

  # -- tenant guards (period_summary) -----------------------------------------

  test "period_summary raises MissingTenantContextError for nil tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      period_summary(tenant: nil, period_start: SUMMARY_START, period_end: SUMMARY_END)
    end
  end

  test "period_summary raises MissingTenantContextError for whitespace tenant" do
    Corvid::TenantContext.current_tenant_identifier = AMBIENT_TENANT
    assert_raises(Corvid::MissingTenantContextError) do
      period_summary(tenant: "  ", period_start: SUMMARY_START, period_end: SUMMARY_END)
    end
  end

  test "period_summary raises CrossTenantAccessError when ambient tenant conflicts" do
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    assert_raises(Corvid::CrossTenantAccessError) do
      period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
    end
  end

  test "period_summary with conflicting ambient tenant runs no isdeaa cost query" do
    Corvid::TenantContext.current_tenant_identifier = OTHER_TENANT
    sql = capture_sql do
      assert_raises(Corvid::CrossTenantAccessError) do
        period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
      end
    end
    refute sql.any? { |statement| statement.include?("corvid_isdeaa_cost_entries") }
  end

  test "period_summary raises ArgumentError for non-String tenant with no ambient tenant" do
    period_kwargs = { period_start: SUMMARY_START, period_end: SUMMARY_END }
    assert_rejects_non_string_tenant(:period_summary, **period_kwargs, tenant: :tnt_122)
    assert_rejects_non_string_tenant(:period_summary, **period_kwargs, tenant: [ TENANT ])
  end

  test "period_summary raises ArgumentError for a tenant string with surrounding whitespace" do
    assert_raises(ArgumentError) do
      period_summary(tenant: "#{TENANT} ", period_start: SUMMARY_START, period_end: SUMMARY_END)
    end
  end

  test "period_summary with padded tenant runs no isdeaa cost query" do
    sql = capture_sql do
      assert_raises(ArgumentError) do
        period_summary(tenant: " #{TENANT} ", period_start: SUMMARY_START, period_end: SUMMARY_END)
      end
    end
    refute sql.any? { |statement| statement.include?("corvid_isdeaa_cost_entries") }
  end

  test "period_summary allows matching ambient tenant" do
    Corvid::TenantContext.current_tenant_identifier = TENANT
    assert_nothing_raised do
      period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
    end
  end

  # -- period_summary shape and empty tenant --------------------------------

  test "period_summary returns top-level keys and date objects" do
    result = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)

    assert_equal TENANT, result[:tenant]
    assert_equal SUMMARY_START, result[:period_start]
    assert_equal SUMMARY_END, result[:period_end]
    assert_kind_of Integer, result[:excluded_straddling_count]
    %i[csc lease_105l].each do |type|
      section = result.fetch(type)
      assert_includes %w[missing complete incomplete], section[:status]
      assert_kind_of Integer, section[:entry_count]
      assert_kind_of Integer, section[:missing_amount_count]
      assert_kind_of Integer, section[:excluded_straddling_count]
      assert section.key?(:total_cents)
      assert section[:groups].is_a?(Array)
    end
  end

  test "a cost type with no entries is missing with nil total not zero cents" do
    result = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)

    %i[csc lease_105l].each do |type|
      section = result.fetch(type)
      assert_equal "missing", section[:status]
      assert_nil section[:total_cents]
      assert_equal 0, section[:entry_count]
      assert_equal 0, section[:missing_amount_count]
      assert_equal [], section[:groups]
    end
    assert_equal 0, result[:excluded_straddling_count]
    %i[csc lease_105l].each do |type|
      assert_equal 0, result.fetch(type)[:excluded_straddling_count]
    end
  end

  # -- scoping and period inclusion -------------------------------------------

  test "period_summary never includes another tenant's entries" do
    record_entry!(
      tenant: OTHER_TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 9_999,
      source_note: "other", recorded_by_identifier: STAFF
    )
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 100,
      source_note: "mine", recorded_by_identifier: STAFF
    )

    csc = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END).fetch(:csc)
    assert_equal "complete", csc[:status]
    assert_equal 100, csc[:total_cents]
    assert_equal 1, csc[:entry_count]
  end

  test "period_summary counts only entries wholly inside the summary range" do
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 100,
      source_note: "inside", recorded_by_identifier: STAFF
    )
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_B,
      period_start: Date.new(2026, 4, 1), period_end: Date.new(2026, 4, 30),
      amount_cents: 200, source_note: "outside", recorded_by_identifier: STAFF
    )
    straddle = record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_B,
      period_start: Date.new(2025, 12, 15), period_end: Date.new(2026, 1, 15),
      amount_cents: 300, source_note: "straddle", recorded_by_identifier: STAFF
    )

    result = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
    csc = result.fetch(:csc)
    assert_equal "complete", csc[:status]
    assert_equal 100, csc[:total_cents]
    assert_equal 1, csc[:entry_count]
    assert_equal 1, result[:excluded_straddling_count]
    refute_includes csc[:groups].map { |g| g[:program_identifier] }, PRG_B
    assert Corvid::IsdeaaCostEntry.unscoped.exists?(straddle.id)
  end

  test "entries straddling the summary end boundary increment excluded_straddling_count" do
    record_entry!(
      tenant: TENANT, cost_type: "lease_105l", facility_identifier: FAC_A,
      period_start: Date.new(2026, 3, 15), period_end: Date.new(2026, 4, 15),
      amount_cents: 50, source_note: "end straddle", recorded_by_identifier: STAFF
    )

    result = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
    assert_equal 1, result[:excluded_straddling_count]
    assert_equal "missing", result.fetch(:lease_105l)[:status]
  end

  test "a csc straddler increments only the csc section excluded_straddling_count" do
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_B,
      period_start: Date.new(2025, 12, 15), period_end: Date.new(2026, 1, 15),
      amount_cents: 40, source_note: "csc straddle", recorded_by_identifier: STAFF
    )

    result = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
    assert_equal 1, result[:excluded_straddling_count]
    assert_equal 1, result.fetch(:csc)[:excluded_straddling_count]
    assert_equal 0, result.fetch(:lease_105l)[:excluded_straddling_count]
    assert_equal result.fetch(:csc)[:excluded_straddling_count] +
      result.fetch(:lease_105l)[:excluded_straddling_count],
      result[:excluded_straddling_count]
  end

  test "a lease straddler increments only the lease section excluded_straddling_count" do
    record_entry!(
      tenant: TENANT, cost_type: "lease_105l", facility_identifier: FAC_B,
      period_start: Date.new(2026, 3, 20), period_end: Date.new(2026, 4, 10),
      amount_cents: 60, source_note: "lease straddle", recorded_by_identifier: STAFF
    )

    result = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
    assert_equal 1, result[:excluded_straddling_count]
    assert_equal 0, result.fetch(:csc)[:excluded_straddling_count]
    assert_equal 1, result.fetch(:lease_105l)[:excluded_straddling_count]
    assert_equal result.fetch(:csc)[:excluded_straddling_count] +
      result.fetch(:lease_105l)[:excluded_straddling_count],
      result[:excluded_straddling_count]
  end

  # -- superseded entries -----------------------------------------------------

  test "period_summary counts the correction not the superseded entry" do
    original = record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 100,
      source_note: "orig", recorded_by_identifier: STAFF
    )
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 250,
      source_note: "fix", recorded_by_identifier: STAFF, corrects_entry: original
    )

    csc = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END).fetch(:csc)
    assert_equal "complete", csc[:status]
    assert_equal 250, csc[:total_cents]
    assert_equal 1, csc[:entry_count]
  end

  # -- complete vs incomplete -------------------------------------------------

  test "period_summary marks incomplete when any counted entry has nil amount" do
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 100,
      source_note: "known", recorded_by_identifier: STAFF
    )
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: Date.new(2026, 2, 1), period_end: Date.new(2026, 2, 28),
      amount_cents: nil, source_note: "unknown", recorded_by_identifier: STAFF
    )

    csc = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END).fetch(:csc)
    assert_equal "incomplete", csc[:status]
    assert_nil csc[:total_cents]
    assert_equal 2, csc[:entry_count]
    assert_equal 1, csc[:missing_amount_count]

    group = csc[:groups].find { |g| g[:program_identifier] == PRG_A }
    assert_equal "incomplete", group[:status]
    assert_nil group[:total_cents]
    assert_equal 2, group[:entry_count]
    assert_equal 1, group[:missing_amount_count]
  end

  test "period_summary sums known amounts exactly for large integer cents" do
    big = 4_000_000_000_000_00
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: big,
      source_note: "a", recorded_by_identifier: STAFF
    )
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: Date.new(2026, 2, 1), period_end: Date.new(2026, 2, 28),
      amount_cents: big, source_note: "b", recorded_by_identifier: STAFF
    )

    csc = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END).fetch(:csc)
    assert_equal "complete", csc[:status]
    assert_equal big * 2, csc[:total_cents]
    assert_instance_of Integer, csc[:total_cents]
  end

  # -- grouping ---------------------------------------------------------------

  test "csc groups by program_identifier and optional facility_identifier" do
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A, facility_identifier: nil,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 10,
      source_note: "a", recorded_by_identifier: STAFF
    )
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A, facility_identifier: FAC_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 20,
      source_note: "b", recorded_by_identifier: STAFF
    )

    groups = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
                 .fetch(:csc)[:groups]
    assert_equal 2, groups.size
    assert groups.any? { |g| g[:program_identifier] == PRG_A && g[:facility_identifier].nil? && g[:total_cents] == 10 }
    assert groups.any? { |g| g[:program_identifier] == PRG_A && g[:facility_identifier] == FAC_A && g[:total_cents] == 20 }
  end

  test "lease_105l groups by facility_identifier and optional program_identifier" do
    record_entry!(
      tenant: TENANT, cost_type: "lease_105l", facility_identifier: FAC_A, program_identifier: nil,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 30,
      source_note: "a", recorded_by_identifier: STAFF
    )
    record_entry!(
      tenant: TENANT, cost_type: "lease_105l", facility_identifier: FAC_A, program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 40,
      source_note: "b", recorded_by_identifier: STAFF
    )

    groups = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
                 .fetch(:lease_105l)[:groups]
    assert_equal 2, groups.size
    assert groups.any? { |g| g[:facility_identifier] == FAC_A && g[:program_identifier].nil? }
    assert groups.any? { |g| g[:facility_identifier] == FAC_A && g[:program_identifier] == PRG_A }
  end

  test "csc groups strip-surrounding-whitespace program identifiers into one bucket" do
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 11,
      source_note: "trim a", recorded_by_identifier: STAFF
    )
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: " #{PRG_A} ",
      period_start: Date.new(2026, 2, 1), period_end: Date.new(2026, 2, 28), amount_cents: 12,
      source_note: "trim b", recorded_by_identifier: STAFF
    )

    groups = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
                 .fetch(:csc)[:groups]
    prg_groups = groups.select { |g| g[:program_identifier] == PRG_A }
    assert_equal 1, prg_groups.size
    assert_equal 23, prg_groups.first[:total_cents]
    assert_equal 2, prg_groups.first[:entry_count]
  end

  test "csc groups nil and blank facility identifiers into one bucket" do
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_B, facility_identifier: nil,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 15,
      source_note: "nil facility", recorded_by_identifier: STAFF
    )
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_B, facility_identifier: "",
      period_start: Date.new(2026, 2, 1), period_end: Date.new(2026, 2, 28), amount_cents: 16,
      source_note: "blank facility", recorded_by_identifier: STAFF
    )

    groups = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
                 .fetch(:csc)[:groups]
    fac_groups = groups.select { |g| g[:program_identifier] == PRG_B }
    assert_equal 1, fac_groups.size
    assert_nil fac_groups.first[:facility_identifier]
    assert_equal 31, fac_groups.first[:total_cents]
    assert_equal 2, fac_groups.first[:entry_count]
  end

  # -- invalid summary periods ------------------------------------------------

  test "period_summary raises ArgumentError for invalid period dates" do
    assert_raises(ArgumentError) do
      period_summary(tenant: TENANT, period_start: "2026-02-30", period_end: SUMMARY_END)
    end
    assert_raises(ArgumentError) do
      period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: "03/04/2026")
    end
    assert_raises(ArgumentError) do
      period_summary(tenant: TENANT, period_start: Time.utc(2026, 1, 1), period_end: SUMMARY_END)
    end
  end

  test "period_summary raises ArgumentError when end is before start" do
    assert_raises(ArgumentError) do
      period_summary(tenant: TENANT, period_start: SUMMARY_END, period_end: SUMMARY_START)
    end
  end

  # -- no leakage of notes, staff, or reimbursement fields --------------------

  test "period_summary omits source_note and recorded_by_identifier values" do
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 1,
      source_note: SECRET_NOTE, recorded_by_identifier: SECRET_STAFF
    )

    result = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
    serialized = "#{result.inspect}#{result.to_json}"
    refute_includes serialized, SECRET_NOTE
    refute_includes serialized, SECRET_STAFF
    refute_includes serialized, "source_note"
    refute_includes serialized, "recorded_by_identifier"
  end

  test "period_summary never includes rate entitlement or reimbursement keys" do
    record_entry!(
      tenant: TENANT, cost_type: "csc", program_identifier: PRG_A,
      period_start: JAN_START, period_end: JAN_END, amount_cents: 1,
      source_note: "x", recorded_by_identifier: STAFF
    )
    result = period_summary(tenant: TENANT, period_start: SUMMARY_START, period_end: SUMMARY_END)
    assert_empty forbidden_summary_keys(result)
  end

  private

  def record_entry_kwargs
    {
      cost_type: "csc",
      program_identifier: PRG_A,
      period_start: JAN_START,
      period_end: JAN_END,
      amount_cents: 1,
      source_note: "n",
      recorded_by_identifier: STAFF
    }
  end

  def record_entry!(**kwargs)
    Corvid::IsdeaaCostService.record_entry!(**kwargs)
  end

  def period_summary(**kwargs)
    Corvid::IsdeaaCostService.period_summary(**kwargs)
  end

  def assert_rejects_non_string_tenant(method_name, **kwargs)
    assert_nil Corvid::TenantContext.current_tenant_identifier
    tenant_value = kwargs.delete(:tenant)
    sql = capture_sql do
      error = assert_raises(ArgumentError) do
        send(method_name, **kwargs.merge(tenant: tenant_value))
      end
      refute_match(/missing keyword/, error.message)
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

  def forbidden_summary_keys(value, path = "")
    hits = []
    case value
    when Hash
      value.each do |key, child|
        key_s = key.to_s.downcase
        FORBIDDEN_SUMMARY_KEYS.each do |forbidden|
          hits << "#{path}#{key}" if key_s.include?(forbidden)
        end
        hits.concat(forbidden_summary_keys(child, "#{path}#{key}."))
      end
    when Array
      value.each_with_index do |child, idx|
        hits.concat(forbidden_summary_keys(child, "#{path}[#{idx}]."))
      end
    end
    hits
  end
end
