# frozen_string_literal: true

require "test_helper"

# corvid#329 (slice 1): an after-hours intake record. Every PHI field the caller
# leaves on the voicemail (patient name, DOB, vendor, callback number, nature of
# emergency) is held only as a vault token (ADR 0003). The required set is
# enforced by the model and again by the database; nothing is defaulted.
class Corvid::AfterHoursIntakeTest < ActiveSupport::TestCase
  TENANT = "tnt_329"
  OTHER_TENANT = "tnt_329_other"
  FACILITY = "fac_329"
  RECEIVED_AT = Time.utc(2026, 3, 3, 4, 15, 0)
  SERVICE_DATE = Date.new(2026, 3, 2)

  TOKEN_COLUMNS = %w[
    patient_name_token date_of_birth_token vendor_token callback_number_token emergency_nature_token
  ].freeze

  REQUIRED_COLUMNS = (%w[tenant_identifier intake_identifier received_at service_date] + TOKEN_COLUMNS).freeze

  def attrs(overrides = {})
    {
      tenant_identifier: TENANT,
      facility_identifier: FACILITY,
      intake_identifier: "ahi_329_#{SecureRandom.hex(4)}",
      received_at: RECEIVED_AT,
      service_date: SERVICE_DATE,
      patient_name_token: "tx_syn329_name",
      date_of_birth_token: "tx_syn329_dob",
      vendor_token: "tx_syn329_vendor",
      callback_number_token: "tx_syn329_cb",
      emergency_nature_token: "tx_syn329_nature"
    }.merge(overrides)
  end

  def raw_row(overrides = {})
    now = Time.utc(2026, 3, 3, 5, 0, 0)
    attrs(created_at: now, updated_at: now).merge(overrides)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_insert(row)
    Corvid::AfterHoursIntake.unscoped { Corvid::AfterHoursIntake.insert_all([ row ]) }
  end

  def unscoped_count
    Corvid::AfterHoursIntake.unscoped.count
  end

  # -- schema ---------------------------------------------------------------

  test "table is corvid_after_hours_intakes with exactly the pinned columns" do
    assert_equal "corvid_after_hours_intakes", Corvid::AfterHoursIntake.table_name
    expected = %w[id tenant_identifier facility_identifier intake_identifier received_at service_date
                  patient_name_token date_of_birth_token vendor_token callback_number_token
                  emergency_nature_token created_at updated_at]
    assert_equal expected.sort, Corvid::AfterHoursIntake.column_names.sort
  end

  # ADR 0002: every Case-domain table has a compound (tenant_identifier,
  # facility_identifier, ...) index.
  test "indexes include tenant, facility and received_at alongside the existing indexes" do
    indexes = ActiveRecord::Base.connection.indexes(:corvid_after_hours_intakes)
    columns = indexes.map(&:columns)

    assert_includes columns, %w[tenant_identifier facility_identifier received_at]
    assert_includes columns, %w[tenant_identifier received_at]
    unique = indexes.find { |index| index.columns == %w[intake_identifier] }
    refute_nil unique, "the intake_identifier index must remain"
    assert unique.unique, "the intake_identifier index must remain unique"
  end

  test "the model is tenant scoped" do
    assert Corvid::AfterHoursIntake.include?(Corvid::TenantScoped)
    assert_raises(Corvid::MissingTenantContextError) { Corvid::AfterHoursIntake.count }
  end

  test "no column stores raw PHI: PHI words appear only in _token columns" do
    forbidden = %w[name dob birth phone number vendor nature note text]
    Corvid::AfterHoursIntake.column_names.each do |column|
      next if column.end_with?("_token")

      forbidden.each do |word|
        refute column.include?(word), "column #{column.inspect} contains #{word.inspect} and is not a _token column"
      end
    end
  end

  test "received_at is a datetime and service_date is a date" do
    cols = Corvid::AfterHoursIntake.columns_hash
    assert_equal :datetime, cols.fetch("received_at").type
    assert_equal :date, cols.fetch("service_date").type
  end

  test "required columns are NOT NULL and facility_identifier is nullable" do
    cols = Corvid::AfterHoursIntake.columns_hash
    REQUIRED_COLUMNS.each do |c|
      assert_equal false, cols.fetch(c).null, "#{c} should be NOT NULL"
    end
    assert_equal true, cols.fetch("facility_identifier").null
  end

  # -- model validations ----------------------------------------------------

  test "a complete record saves under its tenant" do
    with_tenant(TENANT) do
      intake = Corvid::AfterHoursIntake.create!(attrs)
      intake.reload
      assert_equal TENANT, intake.tenant_identifier
      assert_equal FACILITY, intake.facility_identifier
      assert_equal RECEIVED_AT, intake.received_at
      assert_equal SERVICE_DATE, intake.service_date
      TOKEN_COLUMNS.each { |c| assert intake.public_send(c).present? }
    end
  end

  test "facility_identifier may be nil" do
    with_tenant(TENANT) do
      assert Corvid::AfterHoursIntake.create!(attrs(facility_identifier: nil)).persisted?
    end
  end

  (%w[intake_identifier] + TOKEN_COLUMNS).each do |column|
    test "model refuses a nil, empty or whitespace #{column}" do
      with_tenant(TENANT) do
        [ nil, "", "   " ].each do |value|
          intake = Corvid::AfterHoursIntake.new(attrs(column.to_sym => value))
          refute intake.valid?, "#{column}=#{value.inspect} should be invalid"
          assert intake.errors[column.to_sym].any?, "expected an error on #{column} for #{value.inspect}"
        end
        assert_equal 0, Corvid::AfterHoursIntake.count
      end
    end
  end

  %w[received_at service_date].each do |column|
    test "model refuses a missing #{column}" do
      with_tenant(TENANT) do
        intake = Corvid::AfterHoursIntake.new(attrs(column.to_sym => nil))
        refute intake.valid?
        assert intake.errors[column.to_sym].any?
      end
    end
  end

  test "model refuses a blank tenant_identifier that the tenant context default does not replace" do
    with_tenant(TENANT) do
      intake = Corvid::AfterHoursIntake.new(attrs(tenant_identifier: "  "))
      refute intake.valid?
      assert intake.errors[:tenant_identifier].any?
    end
  end

  # -- database constraints -------------------------------------------------

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    raw_insert(raw_row)
    assert_equal 1, unscoped_count
  end

  REQUIRED_COLUMNS.each do |column|
    test "the database refuses NULL #{column}" do
      assert_db_rejects { raw_insert(raw_row(column.to_sym => nil)) }
      assert_equal 0, unscoped_count
    end
  end

  (%w[intake_identifier] + TOKEN_COLUMNS).each do |column|
    test "the database refuses an empty or whitespace-only #{column} on insert" do
      [ "", "   " ].each do |value|
        assert_db_rejects { raw_insert(raw_row(column.to_sym => value)) }
      end
      assert_equal 0, unscoped_count
    end

    test "the database refuses updating #{column} to whitespace" do
      intake = with_tenant(TENANT) { Corvid::AfterHoursIntake.create!(attrs) }
      [ "", "   " ].each do |value|
        assert_db_rejects { intake.update_columns(column.to_sym => value) }
      end
      original = Corvid::AfterHoursIntake.unscoped.where(id: intake.id).pick(column)
      assert original.present?
    end
  end

  test "intake_identifier is unique in the database" do
    raw_insert(raw_row(intake_identifier: "ahi_329_dup"))
    # insert_all would send ON CONFLICT DO NOTHING and silently skip the duplicate; insert_all! does not.
    assert_db_rejects do
      Corvid::AfterHoursIntake.unscoped do
        Corvid::AfterHoursIntake.insert_all!([ raw_row(intake_identifier: "ahi_329_dup", tenant_identifier: OTHER_TENANT) ])
      end
    end
    assert_equal 1, unscoped_count
  end

  test "a second record with the same intake_identifier is refused" do
    with_tenant(TENANT) do
      Corvid::AfterHoursIntake.create!(attrs(intake_identifier: "ahi_329_same"))
      assert_raises(ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique) do
        ActiveRecord::Base.transaction(requires_new: true) do
          Corvid::AfterHoursIntake.create!(attrs(intake_identifier: "ahi_329_same"))
        end
      end
      assert_equal 1, Corvid::AfterHoursIntake.count
    end
  end

  test "another tenant's intake is not visible under this tenant" do
    with_tenant(OTHER_TENANT) { Corvid::AfterHoursIntake.create!(attrs(tenant_identifier: OTHER_TENANT)) }
    with_tenant(TENANT) { assert_equal 0, Corvid::AfterHoursIntake.count }
  end
end
