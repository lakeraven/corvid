# frozen_string_literal: true

require "test_helper"

# OPPS Addendum Q add-on payment for drugs furnished by IHS and tribal
# hospitals (#341). National CMS reference data: no tenant column.
class Corvid::OppsTribalDrugAddonTest < ActiveSupport::TestCase
  SHA = ("a1" * 32).freeze

  def attrs(overrides = {})
    {
      calendar_year: 2026,
      hcpcs_code: "J9999",
      facility_class: "ihs",
      addon_payment: BigDecimal("111.11"),
      release_label: "synthetic_cy2026_addendum_q",
      source_url: "https://example.test/addendum_q_cy2026.csv",
      source_checksum_sha256: SHA
    }.merge(overrides)
  end

  def insert_bypassing_validations(overrides = {})
    now = Time.current
    Corvid::OppsTribalDrugAddon.transaction(requires_new: true) do
      Corvid::OppsTribalDrugAddon.insert_all!([ attrs(overrides).merge(created_at: now, updated_at: now) ])
    end
  end

  test "FACILITY_CLASSES is frozen ihs and tribal" do
    assert_equal %w[ihs tribal], Corvid::OppsTribalDrugAddon::FACILITY_CLASSES
    assert Corvid::OppsTribalDrugAddon::FACILITY_CLASSES.frozen?
  end

  test "uses the corvid_opps_tribal_drug_addons table" do
    assert_equal "corvid_opps_tribal_drug_addons", Corvid::OppsTribalDrugAddon.table_name
  end

  test "has no tenant column" do
    refute_includes Corvid::OppsTribalDrugAddon.column_names, "tenant_id"
  end

  test "addon_payment column is decimal precision 12 scale 2" do
    col = Corvid::OppsTribalDrugAddon.columns_hash.fetch("addon_payment")
    assert_equal :decimal, col.type
    assert_equal 12, col.precision
    assert_equal 2, col.scale
  end

  test "valid with all attributes" do
    assert Corvid::OppsTribalDrugAddon.new(attrs).valid?
  end

  test "requires presence of every column" do
    %i[calendar_year hcpcs_code facility_class addon_payment release_label
       source_url source_checksum_sha256].each do |col|
      record = Corvid::OppsTribalDrugAddon.new(attrs(col => nil))
      refute record.valid?, "expected invalid without #{col}"
      assert record.errors[col].any?, "expected error on #{col}"
    end
  end

  test "addon_payment must be greater than zero" do
    [ BigDecimal("0"), BigDecimal("-1.00") ].each do |amount|
      record = Corvid::OppsTribalDrugAddon.new(attrs(addon_payment: amount))
      refute record.valid?, "expected invalid for #{amount}"
      assert record.errors[:addon_payment].any?
    end
  end

  test "facility_class must be in FACILITY_CLASSES" do
    record = Corvid::OppsTribalDrugAddon.new(attrs(facility_class: "standard"))
    refute record.valid?
    assert record.errors[:facility_class].any?
  end

  test "source_checksum_sha256 must be 64 lowercase hex chars" do
    [ "abc", "A1" * 32, "g" * 64, ("a1" * 32) + "0" ].each do |bad|
      record = Corvid::OppsTribalDrugAddon.new(attrs(source_checksum_sha256: bad))
      refute record.valid?, "expected invalid for #{bad.inspect}"
      assert record.errors[:source_checksum_sha256].any?
    end
  end

  test "source_url must start with https://" do
    [ "http://example.test/q.csv", "ftp://example.test/q.csv", "example.test/q.csv" ].each do |bad|
      record = Corvid::OppsTribalDrugAddon.new(attrs(source_url: bad))
      refute record.valid?, "expected invalid for #{bad}"
      assert record.errors[:source_url].any?
    end
  end

  test "database rejects duplicate year, hcpcs and facility class" do
    insert_bypassing_validations
    assert_raises(ActiveRecord::RecordNotUnique) do
      insert_bypassing_validations(addon_payment: BigDecimal("2222.22"))
    end
  end

  test "database allows same hcpcs and year for the other facility class" do
    insert_bypassing_validations
    insert_bypassing_validations(facility_class: "tribal")
    assert_equal 2, Corvid::OppsTribalDrugAddon.where(hcpcs_code: "J9999").count
  end

  test "database check constraint rejects addon_payment of zero or less" do
    [ BigDecimal("0"), BigDecimal("-5.00") ].each do |amount|
      assert_raises(ActiveRecord::StatementInvalid) do
        insert_bypassing_validations(addon_payment: amount)
      end
    end
  end

  test "database check constraint rejects facility_class outside the list" do
    assert_raises(ActiveRecord::StatementInvalid) do
      insert_bypassing_validations(facility_class: "standard")
    end
  end

  test "database rejects null addon_payment" do
    assert_raises(ActiveRecord::NotNullViolation) do
      insert_bypassing_validations(addon_payment: nil)
    end
  end

  # -- gate round 2 ----------------------------------------------------------

  test "database check constraint rejects calendar_year outside 2000 to 2100" do
    [ 1999, 2101 ].each do |year|
      assert_raises(ActiveRecord::StatementInvalid, "expected StatementInvalid for #{year}") do
        insert_bypassing_validations(calendar_year: year)
      end
    end
  end

  test "database accepts calendar_year boundaries 2000 and 2100" do
    insert_bypassing_validations(calendar_year: 2000)
    insert_bypassing_validations(calendar_year: 2100)
    assert_equal 2, Corvid::OppsTribalDrugAddon.where(calendar_year: [ 2000, 2100 ]).count
  end

  test "database check constraint rejects hcpcs_code not five uppercase alphanumerics" do
    [ "j9999", "J999", "J99999" ].each do |code|
      assert_raises(ActiveRecord::StatementInvalid, "expected StatementInvalid for #{code}") do
        insert_bypassing_validations(hcpcs_code: code)
      end
    end
  end
end
