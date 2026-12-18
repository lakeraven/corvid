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

  # -- cross-tenant writes fail closed (corvid#420) -------------------------

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError, Corvid::MissingTenantContextError
    true
  end

  def assert_no_flag_rows_in_either_tenant
    with_tenant(TENANT) { assert_equal 0, Corvid::MedicaidStateFlag.count }
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::MedicaidStateFlag.count }
  end

  def cross_tenant_flag_attrs(suffix)
    {
      tenant_identifier: OTHER_TENANT,
      person_identifier: "per_420_ct_#{suffix}",
      source_token: "srctok_420_ct_#{suffix}"
    }
  end

  test "refuses a new flag for another tenant on save" do
    with_tenant(TENANT) do
      row = build_flag(**cross_tenant_flag_attrs("save"))
      refute row.save
      assert_includes row.errors[:tenant_identifier], "must equal the current tenant"
    end
    assert_no_flag_rows_in_either_tenant
  end

  test "create! raises RecordInvalid for a new flag for another tenant" do
    with_tenant(TENANT) do
      assert_raises(ActiveRecord::RecordInvalid) do
        build_flag(**cross_tenant_flag_attrs("create_bang")).save!
      end
    end
    assert_no_flag_rows_in_either_tenant
  end

  test "refuses a new flag for another tenant under save(validate: false)" do
    with_tenant(TENANT) do
      row = build_flag(**cross_tenant_flag_attrs("skip_val"))
      refute row.save(validate: false)
      assert_includes row.errors[:tenant_identifier], "must equal the current tenant"
    end
    assert_no_flag_rows_in_either_tenant
  end

  test "save!(validate: false) raises RecordNotSaved for another tenant flag" do
    with_tenant(TENANT) do
      row = build_flag(**cross_tenant_flag_attrs("skip_val_bang"))
      error = assert_raises(ActiveRecord::RecordNotSaved) { row.save!(validate: false) }
      assert_equal row, error.record
      assert_includes row.errors[:tenant_identifier], "must equal the current tenant"
    end
    assert_no_flag_rows_in_either_tenant
  end

  test "save(validate: false) with nil tenant_identifier writes no flag row" do
    with_tenant(TENANT) do
      row = build_flag(person_identifier: "per_420_ct_nil_tnt", source_token: "srctok_420_ct_nil_tnt")
      row.tenant_identifier = nil
      assert refused? { row.save(validate: false) }
    end
    assert_no_flag_rows_in_either_tenant
  end

  test "saves a new flag with an explicit matching tenant on save" do
    with_tenant(TENANT) do
      row = build_flag(
        tenant_identifier: TENANT,
        person_identifier: "per_420_ct_explicit",
        source_token: "srctok_420_ct_explicit"
      )
      assert row.save
      assert row.persisted?
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::MedicaidStateFlag.count }
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::MedicaidStateFlag.count }
  end

  test "saves a new flag with an explicit matching tenant under save(validate: false)" do
    with_tenant(TENANT) do
      row = build_flag(
        tenant_identifier: TENANT,
        person_identifier: "per_420_ct_explicit_nv",
        source_token: "srctok_420_ct_explicit_nv"
      )
      assert row.save(validate: false)
      assert row.persisted?
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::MedicaidStateFlag.count }
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::MedicaidStateFlag.count }
  end

  test "saves a flag when tenant_identifier defaults from context on save" do
    with_tenant(TENANT) do
      row = build_flag(tenant_identifier: nil, person_identifier: "per_420_ct_default", source_token: "srctok_420_ct_default")
      assert_nil row.tenant_identifier
      assert row.save
      assert_equal TENANT, row.tenant_identifier
      assert row.persisted?
    end
    with_tenant(TENANT) { assert_equal 1, Corvid::MedicaidStateFlag.count }
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::MedicaidStateFlag.count }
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

  # -- whitespace-only CHECK gap (corvid#420) -------------------------------

  NBSP = "\u00A0"
  IDEO_SPACE = "\u3000"
  PERSON_RAW = "per_420_raw"
  PERSON_NBSP = "per_420_nbsp"

  WHITESPACE_VIOLATING_PERSON_IDENTIFIERS = {
    "tab_only" => "\t",
    "leading_tab" => "\t#{PERSON_RAW}",
    "trailing_lf" => "#{PERSON_RAW}\n",
    "leading_nbsp" => "#{NBSP}#{PERSON_RAW}",
    "trailing_ideographic_space" => "#{PERSON_RAW}#{IDEO_SPACE}",
    "nbsp_only" => NBSP
  }.freeze

  WHITESPACE_VIOLATING_PERSON_IDENTIFIERS.each do |label, person_identifier|
    test "the database rejects raw person_identifier #{label}" do
      with_tenant(TENANT) do
        assert_db_rejects do
          Corvid::MedicaidStateFlag.insert_all([ raw_row(person_identifier: person_identifier) ])
        end
        assert_equal 0, Corvid::MedicaidStateFlag.count
      end
    end
  end

  test "a raw insert_all of a fully valid state flag row succeeds" do
    with_tenant(TENANT) do
      Corvid::MedicaidStateFlag.insert_all([
        raw_row(person_identifier: "per_420_raw_ok", source_token: "srctok_420_raw_ok")
      ])
      assert_equal 1, Corvid::MedicaidStateFlag.count
    end
  end

  test "model save strips nbsp and ideographic space from person_identifier" do
    with_tenant(TENANT) do
      flag = record(
        person_identifier: "#{NBSP}#{PERSON_NBSP}#{IDEO_SPACE}",
        source_token: "srctok_420_nbsp_save"
      )
      assert_equal PERSON_NBSP, Corvid::MedicaidStateFlag.find(flag.id).person_identifier
    end
  end

  test "a flag saved after nbsp-padded person_identifier is found by canonical identifier" do
    with_tenant(TENANT) do
      flag = record(
        person_identifier: "#{NBSP}#{PERSON_NBSP}#{IDEO_SPACE}",
        source_token: "srctok_420_nbsp_find"
      )
      assert_equal flag.id, Corvid::MedicaidStateFlag.find_by(person_identifier: PERSON_NBSP).id
    end
  end

  # -- saved flag stays in its tenant (corvid#420 round 5) ------------------

  def assert_saved_flag_stays_in_home_tenant
    with_tenant(TENANT) { assert_equal 1, Corvid::MedicaidStateFlag.count }
    with_tenant(OTHER_TENANT) { assert_equal 0, Corvid::MedicaidStateFlag.count }
  end

  test "refuses moving a saved flag to another tenant on update" do
    with_tenant(TENANT) do
      flag = record(person_identifier: "per_420_stay_upd", source_token: "srctok_420_stay_upd")
      refute flag.update(tenant_identifier: OTHER_TENANT)
      assert_includes flag.errors[:tenant_identifier], "cannot be changed"
    end
    assert_saved_flag_stays_in_home_tenant
  end

  test "update! raises RecordInvalid when moving a saved flag to another tenant" do
    with_tenant(TENANT) do
      flag = record(person_identifier: "per_420_stay_upd_bang", source_token: "srctok_420_stay_upd_bang")
      assert_raises(ActiveRecord::RecordInvalid) do
        flag.update!(tenant_identifier: OTHER_TENANT)
      end
    end
    assert_saved_flag_stays_in_home_tenant
  end

  test "refuses moving a saved flag to another tenant under save(validate: false)" do
    with_tenant(TENANT) do
      flag = record(person_identifier: "per_420_stay_nv", source_token: "srctok_420_stay_nv")
      flag.tenant_identifier = OTHER_TENANT
      refute flag.save(validate: false)
    end
    assert_saved_flag_stays_in_home_tenant
  end

  test "save!(validate: false) raises RecordNotSaved when moving a saved flag to another tenant" do
    with_tenant(TENANT) do
      flag = record(person_identifier: "per_420_stay_nv_bang", source_token: "srctok_420_stay_nv_bang")
      flag.tenant_identifier = OTHER_TENANT
      error = assert_raises(ActiveRecord::RecordNotSaved) { flag.save!(validate: false) }
      assert_equal flag, error.record
    end
    assert_saved_flag_stays_in_home_tenant
  end

  test "update_column refuses changing tenant_identifier on a saved flag" do
    with_tenant(TENANT) do
      flag = record(person_identifier: "per_420_stay_col", source_token: "srctok_420_stay_col")
      assert_raises(ActiveRecord::ActiveRecordError) do
        flag.update_column(:tenant_identifier, OTHER_TENANT)
      end
    end
    assert_saved_flag_stays_in_home_tenant
  end

  test "update_columns refuses changing tenant_identifier on a saved flag" do
    with_tenant(TENANT) do
      flag = record(person_identifier: "per_420_stay_cols", source_token: "srctok_420_stay_cols")
      assert_raises(ActiveRecord::ActiveRecordError) do
        flag.update_columns(tenant_identifier: OTHER_TENANT)
      end
    end
    assert_saved_flag_stays_in_home_tenant
  end

  test "a saved flag may still update cleared_at within its tenant" do
    with_tenant(TENANT) do
      flag = record(person_identifier: "per_420_stay_clear", source_token: "srctok_420_stay_clear")
      cleared = Time.utc(2026, 7, 2, 12, 0, 0)
      assert flag.update(cleared_at: cleared)
      flag.reload
      assert_in_delta cleared, flag.cleared_at, 1
      assert_equal TENANT, flag.tenant_identifier
    end
    assert_saved_flag_stays_in_home_tenant
  end
end
