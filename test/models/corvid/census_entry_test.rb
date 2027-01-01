# frozen_string_literal: true

require "test_helper"
require_relative "../../support/db_constraint_helpers"

# corvid#1163: tenant-scoped census row per patient stay (vault tokens only; no ADT payload).
class Corvid::CensusEntryTest < ActiveSupport::TestCase
  include DbConstraintHelpers

  TENANT = "tnt_1163"
  OTHER_TENANT = "tnt_1163_other"
  STAY = "stay-001"
  PROVIDER = "prov-tok-1"
  FACILITY = "FAC-A"
  UNIT = "3W"
  PATIENT = "pt_synthetic-001"
  COVERAGE = "cov_synthetic-001"
  ADMITTED_ON = Date.new(2001, 3, 17)
  DISCHARGED_ON = Date.new(2001, 3, 20)
  INVALID_UTF8 = "stay\xFF".dup.force_encoding("UTF-8")

  teardown do
    Corvid::CensusEntry.unscoped.delete_all if Corvid.const_defined?(:CensusEntry, false)
  end

  def raw_row(overrides = {})
    now = Time.utc(2001, 3, 17, 12, 0, 0)
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      unit: UNIT,
      stay_identifier: STAY,
      provider_token: PROVIDER,
      role: "attending",
      patient_token: PATIENT,
      coverage_token: COVERAGE,
      admitted_on: ADMITTED_ON,
      discharged_on: nil,
      created_at: now,
      updated_at: now
    }.merge(overrides)
  end

  def valid_attrs(**overrides)
    raw_row.except(:created_at, :updated_at).merge(overrides)
  end

  def build_entry(**overrides)
    Corvid::CensusEntry.new(valid_attrs(**overrides))
  end

  def create_entry(**overrides)
    with_tenant(TENANT) { Corvid::CensusEntry.create!(valid_attrs(**overrides)) }
  end

  def assert_refused(attr, **overrides)
    count_before = Corvid::CensusEntry.unscoped.count
    entry = build_entry(**overrides)
    refute entry.save, "expected refusal for #{overrides.inspect}"
    assert entry.errors[attr].any?, "expected error on #{attr}, got #{entry.errors.to_hash}"
    assert_equal count_before, Corvid::CensusEntry.unscoped.count
  end

  # -- constants and schema -------------------------------------------------

  test "inherits ApplicationRecord and includes TenantScoped" do
    assert Corvid::CensusEntry < Corvid::ApplicationRecord
    assert_includes Corvid::CensusEntry.ancestors, Corvid::TenantScoped
  end

  test "table is corvid_census_entries with the pinned columns only" do
    assert_equal "corvid_census_entries", Corvid::CensusEntry.table_name
    expected = %w[id tenant_identifier facility_identifier unit stay_identifier provider_token role
                  patient_token coverage_token admitted_on discharged_on created_at updated_at]
    assert_equal expected.sort, Corvid::CensusEntry.column_names.sort
  end

  test "there is no ADT or payload column" do
    names = Corvid::CensusEntry.column_names
    refute_includes names, "raw_payload"
    refute_includes names, "payload"
    %w[adt hl7 message body].each do |word|
      assert names.none? { |n| n.include?(word) }, "unexpected column containing #{word.inspect} in #{names}"
    end
  end

  test "role list and token patterns are pinned" do
    assert_equal %w[attending consulting], Corvid::CensusEntry::ROLES
    assert_equal(/\A[A-Za-z0-9._-]{1,64}\z/, Corvid::CensusEntry::IDENTIFIER)
    assert_equal(/\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/, Corvid::CensusEntry::VAULT_TOKEN)
    assert_equal(/\A[a-z]{2,4}[_-][A-Za-z0-9_-]{1,128}\z/, Corvid::CensusEntry::PROVIDER_TOKEN)
  end

  test "required columns are NOT NULL and unit coverage and discharge are nullable" do
    cols = Corvid::CensusEntry.columns_hash
    %w[tenant_identifier facility_identifier stay_identifier provider_token role patient_token admitted_on].each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    %w[unit coverage_token discharged_on].each do |c|
      assert_equal true, cols.fetch(c).null, "#{c} should be nullable"
    end
  end

  # -- model validations ----------------------------------------------------

  test "a complete entry saves under the tenant" do
    with_tenant(TENANT) do
      entry = create_entry
      entry.reload
      assert_equal TENANT, entry.tenant_identifier
      assert_equal FACILITY, entry.facility_identifier
      assert_equal UNIT, entry.unit
      assert_equal STAY, entry.stay_identifier
      assert_equal PROVIDER, entry.provider_token
      assert_equal "attending", entry.role
      assert_equal PATIENT, entry.patient_token
      assert_equal COVERAGE, entry.coverage_token
      assert_equal ADMITTED_ON, entry.admitted_on
      assert_nil entry.discharged_on
    end
  end

  test "unit and coverage_token may be nil" do
    with_tenant(TENANT) do
      assert create_entry(unit: nil, coverage_token: nil).persisted?
    end
  end

  test "each role value is accepted" do
    with_tenant(TENANT) do
      %w[attending consulting].each_with_index do |role, idx|
        assert create_entry(stay_identifier: "stay-r#{idx}", role: role).persisted?
      end
    end
  end

  test "an unknown role is refused" do
    with_tenant(TENANT) { assert_refused(:role, role: "primary") }
  end

  test "provider_token accepts prov-tok-1 and pr_synthetic1 and refuses names or bare numbers" do
    with_tenant(TENANT) do
      assert create_entry(provider_token: "pr_synthetic1", stay_identifier: "stay-pr1").persisted?
      assert_refused(:provider_token, provider_token: "Doe, Jane")
      assert_refused(:provider_token, provider_token: "Jane")
      assert_refused(:provider_token, provider_token: "1234567890")
    end
  end

  test "patient_token and coverage_token refuse plain names MRN or numbers" do
    with_tenant(TENANT) do
      assert_refused(:patient_token, patient_token: "1234567890")
      assert_refused(:patient_token, patient_token: "Jane Doe")
      assert_refused(:coverage_token, coverage_token: "medicare")
    end
  end

  test "stay facility and unit refuse overlong or empty identifiers" do
    with_tenant(TENANT) do
      long = "a" * 65
      assert_refused(:stay_identifier, stay_identifier: long)
      assert_refused(:facility_identifier, facility_identifier: long)
      assert_refused(:unit, unit: long)
      assert_refused(:stay_identifier, stay_identifier: "   ")
    end
  end

  test "admitted_on accepts Date or ISO YYYY-MM-DD and refuses ambiguous or impossible dates" do
    with_tenant(TENANT) do
      iso = build_entry(admitted_on: "2001-03-17")
      assert iso.valid?, iso.errors.full_messages.inspect
      assert_equal ADMITTED_ON, iso.admitted_on

      %w[03/17/2001 2001-02-30 not-a-date].each do |bad|
        assert_refused(:admitted_on, admitted_on: bad)
      end
      assert_refused(:admitted_on, admitted_on: Time.zone.local(2001, 3, 17, 9))
    end
  end

  test "admitted_on and discharged_on must be from 1900-01-01 through tomorrow" do
    tomorrow = Date.current.next_day
    with_tenant(TENANT) do
      assert create_entry(admitted_on: Date.new(1900, 1, 1), stay_identifier: "stay-1900").persisted?
      assert create_entry(admitted_on: tomorrow, stay_identifier: "stay-tmrw").persisted?
      [ "0000-01-01", "1899-12-31", Date.new(-1, 1, 1), Date.new(9_999_999, 1, 1), Date.current + 2 ].each do |bad|
        assert_refused(:admitted_on, admitted_on: bad, stay_identifier: "stay-bad-#{bad.hash.abs}")
      end
      [ "1899-12-31", Date.current + 2 ].each do |bad|
        assert_refused(:discharged_on, discharged_on: bad, stay_identifier: "stay-dc-#{bad.hash.abs}")
      end
      assert create_entry(stay_identifier: "stay-dc-ok", discharged_on: tomorrow).persisted?
    end
  end

  test "stay_identifier must contain at least one letter" do
    with_tenant(TENANT) do
      %w[1234567890 2001-0317].each do |stay|
        assert_refused(:stay_identifier, stay_identifier: stay)
      end
    end
  end

  test "provider_token refuses lowercase prefix separator and exactly ten digits" do
    with_tenant(TENANT) do
      %w[npi-1234567890 pr_1234567890].each do |tok|
        assert_refused(:provider_token, provider_token: tok, stay_identifier: "stay-#{tok.hash.abs}")
      end
      assert create_entry(provider_token: "prov-tok-1", stay_identifier: "stay-pt-ok").persisted?
    end
  end

  test "discharged_on before admitted_on is refused on the model" do
    with_tenant(TENANT) do
      assert_refused(:discharged_on, discharged_on: ADMITTED_ON - 1)
    end
  end

  test "admitted_on and discharged_on refuse fractional or Julian calendar Dates" do
    bad_dates = [
      Date.new(2001, 3, 17) + Rational(1, 2),
      Date.new(2001, 3, 4, Date::JULIAN)
    ]
    with_tenant(TENANT) do
      bad_dates.each_with_index do |bad, idx|
        assert_refused(:admitted_on, admitted_on: bad, stay_identifier: "stay-cal-a#{idx}")
      end
      bad_dates.each_with_index do |bad, idx|
        assert_refused(:discharged_on, discharged_on: bad, stay_identifier: "stay-cal-d#{idx}")
      end
    end
  end

  test "admitted_on and discharged_on accept proleptic Gregorian Dates including from a stored row" do
    greg_admit = Date.new(2001, 3, 17, Date::GREGORIAN)
    greg_discharge = Date.new(2001, 3, 20, Date::GREGORIAN)
    with_tenant(TENANT) do
      stored = create_entry(stay_identifier: "stay-greg", admitted_on: greg_admit).reload.admitted_on
      assert_equal Date::GREGORIAN, stored.start
      assert build_entry(stay_identifier: "stay-greg-in", admitted_on: greg_admit).valid?
      discharge = build_entry(stay_identifier: "stay-greg-dc", admitted_on: stored, discharged_on: greg_discharge)
      assert discharge.valid?, discharge.errors.full_messages.inspect
      assert discharge.save
    end
  end

  test "invalid UTF-8 and non-String token fields are refused without raising" do
    with_tenant(TENANT) do
      refute INVALID_UTF8.valid_encoding?
      assert_nothing_raised do
        assert_refused(:stay_identifier, stay_identifier: INVALID_UTF8.dup)
        assert_refused(:provider_token, provider_token: INVALID_UTF8.dup)
        assert_refused(:patient_token, patient_token: INVALID_UTF8.dup)
        assert_refused(:provider_token, provider_token: 42)
      end
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's census rows are invisible" do
    create_entry
    with_tenant(OTHER_TENANT) do
      assert_equal 0, Corvid::CensusEntry.count
      assert_empty Corvid::CensusEntry.all.to_a
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::CensusEntry.count }
  end

  test "queries without tenant context raise" do
    create_entry
    assert_raises(Corvid::MissingTenantContextError) { Corvid::CensusEntry.count }
  end

  # -- database constraints -------------------------------------------------

  test "the database accepts a valid raw row" do
    with_tenant(TENANT) do
      Corvid::CensusEntry.insert_all!([ raw_row ])
      assert_equal 1, Corvid::CensusEntry.count
    end
  end

  test "the database rejects bad role token shapes and discharge before admit on insert_all" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(role: "surgeon") ]) }
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(patient_token: "Jane Doe") ]) }
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(provider_token: "Jane") ]) }
      assert_db_rejects do
        Corvid::CensusEntry.insert_all!([ raw_row(discharged_on: ADMITTED_ON - 1) ])
      end
      assert_equal 0, Corvid::CensusEntry.count
    end
  end

  test "the database rejects stay without letter spaces in identifiers ten-digit provider token and 1899 admit" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(stay_identifier: "1234567890") ]) }
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(stay_identifier: "stay 001") ]) }
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(facility_identifier: "FAC A") ]) }
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(unit: "3 W") ]) }
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(provider_token: "npi-1234567890") ]) }
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(admitted_on: Date.new(1899, 12, 31)) ]) }
      assert_equal 0, Corvid::CensusEntry.count
    end
  end

  test "the database enforces uniqueness on tenant_identifier and stay_identifier" do
    with_tenant(TENANT) do
      Corvid::CensusEntry.insert_all!([ raw_row ])
      assert_db_rejects { Corvid::CensusEntry.insert_all!([ raw_row(provider_token: "prov-tok-2") ]) }
    end
  end

  test "the database rejects discharged_on before admitted_on via update_column" do
    with_tenant(TENANT) do
      entry = create_entry
      assert_db_rejects_update(entry, discharged_on: ADMITTED_ON - 1)
    end
  end
end
