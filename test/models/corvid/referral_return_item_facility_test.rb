# frozen_string_literal: true

require "test_helper"

# corvid#1004: an item's facility_identifier is its referral's, and an
# event's is its item's. nil only when the parent's is nil; otherwise a
# String, non-blank, equal to its own strip and equal to the parent's.
# Anything else is a validation error and is not stored. The database
# refuses a blank or padded value on both tables (it cannot compare across
# tables; the read side does that).
class Corvid::ReferralReturnItemFacilityTest < ActiveSupport::TestCase
  TENANT = "tnt_1004"
  FACILITY = "fac_1004"
  STAFF = "staff_1004_1"
  T0 = Time.utc(2026, 12, 1, 15, 0, 0)

  REFUSED_FACILITIES = [ "", "  ", " fac_1004 ", "fac_1004 ", "\tfac_1004", "fac_1004_other" ].freeze

  def build_referral(suffix = "a", facility: FACILITY)
    kase = Corvid::Case.create!(patient_identifier: "pt_1004_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_#{suffix}", facility_identifier: facility)
  end

  def build_item(referral, facility)
    Corvid::ReferralReturnItem.new(
      referral: referral, facility_identifier: facility, kind: "order", source_channel: "fax",
      recorded_by_identifier: STAFF
    )
  end

  def build_event(item, facility)
    Corvid::ReferralReturnItemEvent.new(
      referral_return_item: item, facility_identifier: facility, status: "expected", occurred_at: T0,
      actor_identifier: STAFF
    )
  end

  def assert_refused(record, label)
    refute record.valid?, "#{label} should be invalid"
    assert record.errors[:facility_identifier].any?, "#{label} should be a facility_identifier error"
    refute record.save, "#{label} should not be stored"
  end

  def assert_db_rejects(&block)
    error = assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
    assert_match(/check/i, error.message)
  end

  # -- item -----------------------------------------------------------------

  test "an item whose facility differs from its referral's, or is blank or padded, is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      REFUSED_FACILITIES.each do |facility|
        assert_refused(build_item(referral, facility), "item facility #{facility.inspect}")
      end
      assert_equal 0, Corvid::ReferralReturnItem.unscoped.where(referral_id: referral.id).count
    end
  end

  test "an item with no facility on a referral that has one is refused" do
    with_tenant(TENANT) do
      assert_refused(build_item(build_referral, nil), "nil item facility")
    end
  end

  test "an item facility that is not a String is refused even when it casts to the referral's" do
    with_tenant(TENANT) do
      referral = build_referral(facility: "1004")
      assert_refused(build_item(referral, 1004), "Integer item facility")
    end
  end

  test "an item with no facility on a referral with no facility is accepted" do
    with_tenant(TENANT) do
      assert build_item(build_referral(facility: nil), nil).save
    end
  end

  test "an item with a facility on a referral with no facility is refused" do
    with_tenant(TENANT) do
      assert_refused(build_item(build_referral(facility: nil), FACILITY), "item facility on a facility-less referral")
    end
  end

  # -- event ----------------------------------------------------------------

  test "an event whose facility differs from its item's, or is blank or padded, is refused" do
    with_tenant(TENANT) do
      item = build_item(build_referral, FACILITY).tap(&:save!)
      REFUSED_FACILITIES.each do |facility|
        assert_refused(build_event(item, facility), "event facility #{facility.inspect}")
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.unscoped.where(referral_return_item_id: item.id).count
    end
  end

  test "an event with no facility under an item that has one is refused" do
    with_tenant(TENANT) do
      item = build_item(build_referral, FACILITY).tap(&:save!)
      assert_refused(build_event(item, nil), "nil event facility")
    end
  end

  test "an event facility that is not a String is refused even when it casts to the item's" do
    with_tenant(TENANT) do
      item = build_item(build_referral(facility: "1004"), "1004").tap(&:save!)
      assert_refused(build_event(item, 1004), "Integer event facility")
    end
  end

  test "an event with no facility under an item with no facility is accepted" do
    with_tenant(TENANT) do
      item = build_item(build_referral(facility: nil), nil).tap(&:save!)
      assert build_event(item, nil).save
    end
  end

  test "an event with a facility under an item with no facility is refused" do
    with_tenant(TENANT) do
      item = build_item(build_referral(facility: nil), nil).tap(&:save!)
      assert_refused(build_event(item, FACILITY), "event facility under a facility-less item")
    end
  end

  # -- database -------------------------------------------------------------

  def raw_item_sql(referral, facility_sql)
    conn = ActiveRecord::Base.connection
    conn.select_value(<<~SQL)
      INSERT INTO corvid_referral_return_items
        (tenant_identifier, facility_identifier, referral_type, referral_id, kind, source_channel,
         recorded_by_identifier, created_at, updated_at)
      VALUES (#{conn.quote(TENANT)}, #{facility_sql}, 'Corvid::PrcReferral', #{referral.id},
              'order', 'fax', #{conn.quote(STAFF)}, NOW(), NOW())
      RETURNING id
    SQL
  end

  def raw_event_sql(item_id, facility_sql)
    conn = ActiveRecord::Base.connection
    conn.execute(<<~SQL)
      INSERT INTO corvid_referral_return_item_events
        (tenant_identifier, facility_identifier, referral_return_item_id, status, occurred_at,
         actor_identifier, source_document_token, match_identifier_kinds, rejection_reason, created_at, updated_at)
      VALUES (#{conn.quote(TENANT)}, #{facility_sql}, #{item_id}, 'expected', #{conn.quote(T0)},
              #{conn.quote(STAFF)}, NULL, ARRAY[]::varchar[], NULL, NOW(), NOW())
    SQL
  end

  DB_REFUSED_FACILITIES = [ "", "  ", " fac_1004 " ].freeze

  test "the database refuses an item with a blank or padded facility" do
    with_tenant(TENANT) do
      referral = build_referral
      conn = ActiveRecord::Base.connection
      DB_REFUSED_FACILITIES.each do |facility|
        assert_db_rejects { raw_item_sql(referral, conn.quote(facility)) }
      end
    end
  end

  test "the database refuses an event with a blank or padded facility" do
    with_tenant(TENANT) do
      item_id = raw_item_sql(build_referral, ActiveRecord::Base.connection.quote(FACILITY))
      conn = ActiveRecord::Base.connection
      DB_REFUSED_FACILITIES.each do |facility|
        assert_db_rejects { raw_event_sql(item_id, conn.quote(facility)) }
      end
    end
  end

  test "the database accepts a NULL or well-formed facility on both tables" do
    with_tenant(TENANT) do
      conn = ActiveRecord::Base.connection
      referral = build_referral
      item_id = raw_item_sql(referral, conn.quote(FACILITY))
      raw_event_sql(item_id, conn.quote(FACILITY))
      null_item_id = raw_item_sql(referral, "NULL")
      raw_event_sql(null_item_id, "NULL")
      assert_equal 2, Corvid::ReferralReturnItemEvent.unscoped.where(referral_return_item_id: [ item_id, null_item_id ]).count
    end
  end
end
