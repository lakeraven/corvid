# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"

# corvid#1163: apply admit and discharge ADT-derived events to the provider census.
class Corvid::CensusTest < ActiveSupport::TestCase
  include DbConstraintHelpers

  TENANT = "tnt_1163"
  OTHER_TENANT = "tnt_1163_other"
  STAY = "stay-001"
  OTHER_STAY = "stay-002"
  PROVIDER = "prov-tok-1"
  OTHER_PROVIDER = "prov-tok-2"
  FACILITY = "FAC-A"
  OTHER_FACILITY = "FAC-B"
  UNIT = "3W"
  PATIENT = "pt_synthetic-001"
  COVERAGE = "cov_synthetic-001"
  ADMITTED_ON = Date.new(2001, 3, 17)
  DISCHARGED_ON = Date.new(2001, 3, 20)
  DAY_AFTER_DISCHARGE = Date.new(2001, 3, 21)

  teardown do
    Corvid::CensusEntry.unscoped.delete_all if Corvid.const_defined?(:CensusEntry, false)
  end

  def admit_event(**overrides)
    {
      type: :admit,
      stay_identifier: STAY,
      provider_token: PROVIDER,
      facility_identifier: FACILITY,
      unit: UNIT,
      admitted_on: ADMITTED_ON,
      role: :attending,
      patient_token: PATIENT,
      coverage_token: COVERAGE
    }.merge(overrides)
  end

  def discharge_event(**overrides)
    {
      type: :discharge,
      stay_identifier: STAY,
      discharged_on: DISCHARGED_ON,
      facility_identifier: FACILITY
    }.merge(overrides)
  end

  def apply(event)
    Corvid::Census.apply(event)
  end

  def apply_in_tenant(event, tenant: TENANT)
    with_tenant(tenant) { apply(event) }
  end

  def census_count
    Corvid::CensusEntry.unscoped.count
  end

  def assert_refused(result, reason, count_before)
    refute result.applied?, "expected refusal, got applied entry #{result.entry&.id}"
    assert_equal reason, result.reason
    assert_nil result.entry
    assert_equal count_before, census_count
  end

  def assert_applied(result, count_after: nil)
    assert result.applied?, "expected applied, got #{result.reason}"
    assert_nil result.reason
    assert_kind_of Corvid::CensusEntry, result.entry
    assert_equal count_after, census_count if count_after
    result
  end

  # -- happy paths and for_provider -----------------------------------------

  test "admit creates a census row and for_provider lists it on the admit date" do
    with_tenant(TENANT) do
      result = assert_applied(apply(admit_event), count_after: 1)
      assert_equal STAY, result.entry.stay_identifier
      assert_equal PROVIDER, result.entry.provider_token

      on_admit = Corvid::Census.for_provider(PROVIDER, on: ADMITTED_ON)
      assert_equal [ result.entry.id ], on_admit.map(&:id)
    end
  end

  test "discharge removes the stay from for_provider on the day after discharge" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event), count_after: 1)
      assert_applied(apply(discharge_event), count_after: 1)

      on_discharge = Corvid::Census.for_provider(PROVIDER, on: DISCHARGED_ON)
      assert_equal 1, on_discharge.size, "discharge day should still list the stay"

      after = Corvid::Census.for_provider(PROVIDER, on: DAY_AFTER_DISCHARGE)
      assert_empty after
    end
  end

  test "role accepts symbol or string attending and consulting" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event(role: :consulting, stay_identifier: OTHER_STAY)), count_after: 1)
      assert_applied(apply(admit_event(role: "attending", stay_identifier: "stay-003")), count_after: 2)
    end
  end

  test "admitted_on and discharged_on accept ISO date strings" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event(admitted_on: "2001-03-17")), count_after: 1)
      assert_applied(apply(discharge_event(discharged_on: "2001-03-20")), count_after: 1)
    end
  end

  test "for_provider raises ArgumentError on malformed provider_token or date" do
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::Census.for_provider("Jane Doe", on: ADMITTED_ON) }
      assert_raises(ArgumentError) { Corvid::Census.for_provider(PROVIDER, on: "03/17/2001") }
      assert_raises(ArgumentError) { Corvid::Census.for_provider(PROVIDER, on: nil) }
    end
  end

  test "for_provider raises ArgumentError when on is before 1900-01-01 or after 9999-12-31 at call time" do
    with_tenant(TENANT) { assert_applied(apply(admit_event), count_after: 1) }
    with_tenant(TENANT) do
      assert_raises(ArgumentError) { Corvid::Census.for_provider(PROVIDER, on: Date.new(1899, 12, 31)) }
      assert_raises(ArgumentError) { Corvid::Census.for_provider(PROVIDER, on: Date.new(9_999_999, 1, 1)) }
    end
  end

  test "event dates must be from 1900-01-01 through tomorrow refused without raising or writing" do
    floor = Date.new(1900, 1, 1)
    tomorrow = Date.current.next_day
    bad_admits = [ "0000-01-01", "1899-12-31", Date.new(-1, 1, 1), Date.new(9_999_999, 1, 1), Date.current + 2 ]
    count_before = census_count
    with_tenant(TENANT) do
      assert_nothing_raised do
        bad_admits.each { |d| assert_refused(apply(admit_event(admitted_on: d)), :invalid_admitted_on, count_before) }
        assert_applied(apply(admit_event(admitted_on: floor, stay_identifier: "stay-floor")), count_after: count_before + 1)
        assert_applied(apply(admit_event(admitted_on: tomorrow, stay_identifier: "stay-tmrw")), count_after: count_before + 2)
      end
    end
  end

  test "discharge dates must be from 1900-01-01 through tomorrow and a good discharge follows a refused far future" do
    bad = [ "0000-01-01", "1899-12-31", Date.current + 2, Date.new(9_999_999, 1, 1) ]
    with_tenant(TENANT) do
      assert_applied(apply(admit_event), count_after: 1)
      count_before = census_count
      assert_nothing_raised do
        bad.each { |d| assert_refused(apply(discharge_event(discharged_on: d)), :invalid_discharged_on, count_before) }
      end
      assert_applied(apply(discharge_event), count_after: count_before)
    end
  end

  test "stay_identifier without a letter is invalid_stay_identifier on admit and discharge" do
    count_before = census_count
    with_tenant(TENANT) do
      %w[1234567890 2001-0317].each do |stay|
        assert_refused(apply(admit_event(stay_identifier: stay)), :invalid_stay_identifier, count_before)
      end
      assert_applied(apply(admit_event), count_after: 1)
      count_before = census_count
      assert_refused(apply(discharge_event(stay_identifier: "1234567890")), :invalid_stay_identifier, count_before)
    end
  end

  test "provider_token that is prefix separator and exactly ten digits is invalid_provider_token" do
    count_before = census_count
    with_tenant(TENANT) do
      %w[npi-1234567890 pr_1234567890].each do |tok|
        assert_refused(apply(admit_event(provider_token: tok)), :invalid_provider_token, count_before)
      end
      assert_applied(apply(admit_event), count_after: 1)
    end
  end

  test "non-blank tenant identifier with slash and space admits lists and discharges like any tenant" do
    odd_tenant = "tnt/a 1163"
    stay = "stay-slash-1163"
    with_tenant(odd_tenant) do
      assert_applied(apply(admit_event(stay_identifier: stay)), count_after: 1)
      assert_equal 1, Corvid::Census.for_provider(PROVIDER, on: ADMITTED_ON).size
      assert_applied(apply(discharge_event(stay_identifier: stay)), count_after: 1)
    end
    Corvid::CensusEntry.unscoped.where(tenant_identifier: odd_tenant).delete_all
  end

  # -- event shape refusals -------------------------------------------------

  test "non-Hash event is invalid_event and writes nothing" do
    count_before = census_count
    with_tenant(TENANT) do
      assert_refused(apply(nil), :invalid_event, count_before)
      assert_refused(apply("admit"), :invalid_event, count_before)
    end
  end

  test "unknown type including string admit A99 and nil is unknown_event_type" do
    count_before = census_count
    with_tenant(TENANT) do
      [ "admit", "A99", nil, :transfer ].each do |bad_type|
        assert_refused(apply(admit_event(type: bad_type)), :unknown_event_type, count_before)
      end
    end
  end

  test "unexpected fields and string keys are unexpected_field" do
    count_before = census_count
    with_tenant(TENANT) do
      assert_refused(apply(admit_event(raw_payload: "MSH|...")), :unexpected_field, count_before)
      assert_refused(apply({ "type" => :admit, **admit_event.except(:type) }), :unexpected_field, count_before)
    end
  end

  test "missing blank or nil stay_identifier is missing_stay_identifier" do
    count_before = census_count
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        assert_refused(apply(admit_event(stay_identifier: blank)), :missing_stay_identifier, count_before)
      end
    end
  end

  test "missing or malformed admit fields use invalid_<key> reasons" do
    count_before = census_count
    with_tenant(TENANT) do
      assert_refused(apply(admit_event(provider_token: "Jane")), :invalid_provider_token, count_before)
      assert_refused(apply(admit_event(patient_token: "12345")), :invalid_patient_token, count_before)
      assert_refused(apply(admit_event(admitted_on: "03/17/2001")), :invalid_admitted_on, count_before)
      assert_refused(apply(admit_event(role: :primary)), :invalid_role, count_before)
      assert_refused(apply(admit_event(facility_identifier: nil)), :invalid_facility_identifier, count_before)
    end
  end

  test "a refused result does not echo the rejected value" do
    with_tenant(TENANT) do
      result = apply(admit_event(patient_token: "1234567890"))
      refute result.applied?
      assert_equal :invalid_patient_token, result.reason
      assert_nil result.entry
      refute_includes result.inspect, "1234567890"
    end
  end

  # -- admit idempotency and conflicts --------------------------------------

  test "redelivered identical admit is applied without a new row or changes" do
    with_tenant(TENANT) do
      first = assert_applied(apply(admit_event), count_after: 1)
      second = assert_applied(apply(admit_event), count_after: 1)
      assert_equal first.entry.id, second.entry.id
      first.entry.reload
      second.entry.reload
      assert_equal first.entry.updated_at, second.entry.updated_at
    end
  end

  test "admit with different values for an existing stay is conflicting_admit" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event), count_after: 1)
      count_before = census_count
      assert_refused(apply(admit_event(provider_token: OTHER_PROVIDER)), :conflicting_admit, count_before)
    end
  end

  test "redelivered identical admit does not reopen a discharged stay" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event), count_after: 1)
      assert_applied(apply(discharge_event), count_after: 1)
      entry = Corvid::CensusEntry.find_by!(stay_identifier: STAY)
      assert_equal DISCHARGED_ON, entry.discharged_on

      assert_applied(apply(admit_event), count_after: 1)
      entry.reload
      assert_equal DISCHARGED_ON, entry.discharged_on
      assert_empty Corvid::Census.for_provider(PROVIDER, on: DAY_AFTER_DISCHARGE)
    end
  end

  # -- discharge rules ------------------------------------------------------

  test "discharge for unknown stay is unknown_stay" do
    count_before = census_count
    with_tenant(TENANT) do
      assert_refused(apply(discharge_event), :unknown_stay, count_before)
    end
  end

  test "discharge with discharged_on before admitted_on is invalid_discharged_on" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event), count_after: 1)
      count_before = census_count
      assert_refused(apply(discharge_event(discharged_on: ADMITTED_ON - 1)), :invalid_discharged_on, count_before)
    end
  end

  test "redelivered identical discharge is applied unchanged" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event), count_after: 1)
      first = assert_applied(apply(discharge_event), count_after: 1)
      second = assert_applied(apply(discharge_event), count_after: 1)
      assert_equal first.entry.id, second.entry.id
      assert_equal DISCHARGED_ON, second.entry.discharged_on
    end
  end

  test "discharge with a different date is conflicting_discharge" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event), count_after: 1)
      assert_applied(apply(discharge_event), count_after: 1)
      count_before = census_count
      assert_refused(apply(discharge_event(discharged_on: DISCHARGED_ON + 1)), :conflicting_discharge, count_before)
    end
  end

  test "discharge with mismatched facility is facility_mismatch" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event), count_after: 1)
      count_before = census_count
      assert_refused(apply(discharge_event(facility_identifier: OTHER_FACILITY)), :facility_mismatch, count_before)
    end
  end

  test "discharge may omit facility_identifier" do
    with_tenant(TENANT) do
      assert_applied(apply(admit_event), count_after: 1)
      assert_applied(apply(discharge_event(facility_identifier: nil)), count_after: 1)
    end
  end

  # -- tenant guards --------------------------------------------------------

  test "apply raises MissingTenantContextError before any write when tenant is unset" do
    Corvid::TenantContext.reset!
    count_before = census_count
    events = [ admit_event, admit_event(type: "A99"), discharge_event, nil ]
    events.each do |event|
      sql = capture_sql do
        assert_raises(Corvid::MissingTenantContextError) { apply(event) }
      end
      refute sql.any? { |statement| statement.match?(/INSERT INTO.+corvid_census_entries/i) },
             "event #{event.inspect} must not write without tenant"
    end
    assert_equal count_before, census_count
  end

  test "apply raises MissingTenantContextError for blank tenant" do
    Corvid::TenantContext.current_tenant_identifier = "   "
    count_before = census_count
    assert_raises(Corvid::MissingTenantContextError) { apply(admit_event) }
    assert_equal count_before, census_count
  end

  test "for_provider raises MissingTenantContextError without tenant" do
    Corvid::TenantContext.reset!
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::Census.for_provider(PROVIDER, on: ADMITTED_ON)
    end
  end

  test "tenant B cannot see or discharge tenant A stay" do
    apply_in_tenant(admit_event)
    with_tenant(OTHER_TENANT) do
      assert_empty Corvid::Census.for_provider(PROVIDER, on: ADMITTED_ON)
      count_before = census_count
      assert_refused(apply(discharge_event), :unknown_stay, count_before)
    end
    with_tenant(TENANT) do
      assert_equal 1, Corvid::Census.for_provider(PROVIDER, on: ADMITTED_ON).size
    end
  end

  test "for_provider and apply stay on current tenant inside CensusEntry.unscoped" do
    apply_in_tenant(admit_event(stay_identifier: OTHER_STAY), tenant: OTHER_TENANT)
    b_row = Corvid::CensusEntry.unscoped.find_by!(tenant_identifier: OTHER_TENANT, stay_identifier: OTHER_STAY)
    b_snapshot = b_row.attributes.slice("discharged_on", "updated_at")

    rel = nil
    with_tenant(TENANT) do
      Corvid::CensusEntry.unscoped do
        assert_empty Corvid::Census.for_provider(PROVIDER, on: ADMITTED_ON)
        count_before = census_count
        assert_refused(apply(discharge_event(stay_identifier: OTHER_STAY)), :unknown_stay, count_before)
        rel = Corvid::Census.for_provider(PROVIDER, on: ADMITTED_ON)
      end
    end
    assert_empty rel.load

    b_row.reload
    assert_equal b_snapshot, b_row.attributes.slice("discharged_on", "updated_at")
  end

  test "apply under CensusEntry.unscoped foreign-tenant scoping writes current tenant only" do
    apply_in_tenant(admit_event(stay_identifier: OTHER_STAY), tenant: OTHER_TENANT)
    b_count = Corvid::CensusEntry.unscoped.where(tenant_identifier: OTHER_TENANT).count

    with_tenant(TENANT) do
      Corvid::CensusEntry.unscoped.where(tenant_identifier: OTHER_TENANT).scoping do
        rows_before = census_count
        first = assert_applied(apply(admit_event), count_after: rows_before + 1)
        assert_equal TENANT, first.entry.tenant_identifier
        second = assert_applied(apply(admit_event), count_after: rows_before + 1)
        assert_equal first.entry.id, second.entry.id
        assert_applied(apply(discharge_event), count_after: rows_before + 1)
      end
    end

    assert_equal b_count, Corvid::CensusEntry.unscoped.where(tenant_identifier: OTHER_TENANT).count
    refute Corvid::CensusEntry.unscoped.exists?(tenant_identifier: OTHER_TENANT, stay_identifier: STAY)
  end

  test "fractional or Julian calendar dates are refused on events and for_provider on" do
    bad_dates = [
      Date.new(2001, 3, 17) + Rational(1, 2),
      Date.new(2001, 3, 4, Date::JULIAN)
    ]
    count_before = census_count
    with_tenant(TENANT) do
      bad_dates.each { |bad| assert_refused(apply(admit_event(admitted_on: bad)), :invalid_admitted_on, count_before) }
      assert_applied(apply(admit_event), count_after: count_before + 1)
      locked = census_count
      bad_dates.each { |bad| assert_refused(apply(discharge_event(discharged_on: bad)), :invalid_discharged_on, locked) }
      bad_dates.each { |bad| assert_raises(ArgumentError) { Corvid::Census.for_provider(PROVIDER, on: bad) } }
    end
  end

  test "proleptic Gregorian Dates are accepted on apply discharge for_provider and from a stored row" do
    greg_admit = Date.new(2001, 3, 17, Date::GREGORIAN)
    greg_discharge = Date.new(2001, 3, 20, Date::GREGORIAN)
    stay = "stay-greg-1163"
    with_tenant(TENANT) do
      count_before = census_count
      assert_applied(apply(admit_event(stay_identifier: stay, admitted_on: greg_admit)), count_after: count_before + 1)
      stored = Corvid::CensusEntry.find_by!(stay_identifier: stay).admitted_on
      assert_equal Date::GREGORIAN, stored.start
      assert_equal 1, Corvid::Census.for_provider(PROVIDER, on: stored).size
      assert_equal 1, Corvid::Census.for_provider(PROVIDER, on: greg_admit).size
      assert_applied(apply(discharge_event(stay_identifier: stay, discharged_on: greg_discharge)), count_after: count_before + 1)
    end
  end

  test "apply and for_provider raise MissingTenantContextError for unicode whitespace tenant" do
    Corvid::TenantContext.current_tenant_identifier = "\u2003"
    count_before = census_count
    assert_raises(Corvid::MissingTenantContextError) { apply(admit_event) }
    assert_equal count_before, census_count
    assert_raises(Corvid::MissingTenantContextError) { Corvid::Census.for_provider(PROVIDER, on: ADMITTED_ON) }
  end
end
