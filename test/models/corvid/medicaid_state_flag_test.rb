# frozen_string_literal: true

require "test_helper"

# corvid#420: state Medicaid work-reporting and six-month renewal flags;
# a missing exemption record reads unknown, never not_exempt.
class Corvid::MedicaidStateFlagTest < ActiveSupport::TestCase
  TENANT = "tnt_420"
  OTHER_TENANT = "tnt_420_other"
  FACILITY = "fac_420"
  STAFF = "staff_420_1"
  PERSON = "per_420_a"
  SOURCE = "srctok_420_a"
  FLAGGED_ON = Date.new(2026, 7, 1)

  def build_flag(**attrs)
    Corvid::MedicaidStateFlag.new(
      {
        person_identifier: PERSON,
        flag_type: "work_reporting",
        flagged_on: FLAGGED_ON,
        source_token: SOURCE,
        recorded_by_identifier: STAFF,
        facility_identifier: FACILITY
      }.merge(attrs)
    )
  end

  def record(**attrs)
    build_flag(**attrs).tap(&:save!)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      person_identifier: PERSON,
      flag_type: "work_reporting",
      flagged_on: FLAGGED_ON,
      source_token: SOURCE,
      recorded_by_identifier: STAFF,
      cleared_at: nil
    }.merge(overrides)
  end

  test "flag types are work_reporting and six_month_renewal" do
    assert_equal %w[work_reporting six_month_renewal], Corvid::MedicaidStateFlag::FLAG_TYPES
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) { Corvid::MedicaidStateFlag.first }
  end

  test "both flag types are accepted and unknown flag_type is refused" do
    with_tenant(TENANT) do
      Corvid::MedicaidStateFlag::FLAG_TYPES.each do |ft|
        assert record(flag_type: ft, person_identifier: "#{PERSON}_#{ft}").persisted?
      end
      bad = build_flag(flag_type: "annual_review")
      refute bad.save
      assert bad.errors[:flag_type].any?
    end
  end

  test "the database rejects an unknown flag_type" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::MedicaidStateFlag.insert_all([ raw_row(flag_type: "bogus") ]) }
      assert_equal 0, Corvid::MedicaidStateFlag.count
    end
  end

  test "open scope returns only rows with cleared_at null" do
    with_tenant(TENANT) do
      open_flag = record(person_identifier: "per_420_open")
      record(person_identifier: "per_420_cleared", cleared_at: Time.utc(2026, 7, 2, 12, 0, 0))

      assert_equal [ open_flag.id ], Corvid::MedicaidStateFlag.open.pluck(:id)
    end
  end

  test "person_identifier and source_token are filtered from inspect" do
    with_tenant(TENANT) do
      flag = record
      inspected = flag.inspect
      refute_includes inspected, PERSON
      refute_includes inspected, SOURCE
      assert_includes inspected, "[FILTERED]"
    end
  end

  test "another tenant's flags are invisible" do
    with_tenant(OTHER_TENANT) { record }

    with_tenant(TENANT) do
      assert_equal 0, Corvid::MedicaidStateFlag.count
    end
  end

  # -- person_identifier normalised on write (corvid#420 round 3) -----------

  test "person_identifier is stripped before save" do
    with_tenant(TENANT) do
      flag = record(person_identifier: " per_420_pad ", source_token: "srctok_420_pad")
      assert_equal "per_420_pad", Corvid::MedicaidStateFlag.find(flag.id).person_identifier
    end
  end

  test "whitespace-only person_identifier is refused on save" do
    with_tenant(TENANT) do
      bad = build_flag(person_identifier: "   ")
      refute bad.save
      assert bad.errors[:person_identifier].any?
    end
  end

  test "the database rejects btrim-violating person_identifier" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::MedicaidStateFlag.insert_all([ raw_row(person_identifier: " per_420_raw") ]) }
      assert_db_rejects { Corvid::MedicaidStateFlag.insert_all([ raw_row(person_identifier: "") ]) }
    end
  end
end
