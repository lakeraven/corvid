# frozen_string_literal: true

require "test_helper"

# corvid#1004: the database cannot compare facilities across tables, so a raw
# row can carry a well-formed facility that is not its parent's. The read
# side refuses such a trail with IndeterminateTrail (could not determine)
# rather than answering. record! copies the referral's facility and takes no
# facility of its own.
class Corvid::ReferralReturnItemsFacilityTrailTest < ActiveSupport::TestCase
  TENANT = "tnt_1004"
  FACILITY = "fac_1004"
  OTHER_FACILITY = "fac_1004_other"
  STAFF = "staff_1004_1"
  T0 = Time.utc(2026, 12, 1, 15, 0, 0)
  DOC = "dc_01JF1004000000000000000FAC"

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_1004_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_#{suffix}", facility_identifier: FACILITY)
  end

  def record_received(referral)
    Corvid::ReferralReturnItems.record!(
      referral, kind: "order", source_channel: "fax", status: "received", occurred_at: T0,
                actor_identifier: STAFF, source_document_token: DOC, match_identifier_kinds: %w[name date_of_birth]
    )
  end

  def facility_sql(facility)
    facility.nil? ? "NULL" : ActiveRecord::Base.connection.quote(facility)
  end

  # A rejection whose facility is +facility+, appended raw to a received
  # item. Without the facility rule the item would answer "not received".
  def insert_event(item, facility)
    conn = ActiveRecord::Base.connection
    conn.execute(<<~SQL)
      INSERT INTO corvid_referral_return_item_events
        (tenant_identifier, facility_identifier, referral_return_item_id, status, occurred_at,
         actor_identifier, source_document_token, match_identifier_kinds, rejection_reason, created_at, updated_at)
      VALUES (#{conn.quote(TENANT)}, #{facility_sql(facility)}, #{item.id}, 'rejected',
              #{conn.quote(T0 + 1.minute)}, #{conn.quote(STAFF)}, NULL, ARRAY[]::varchar[], 'wrong_patient',
              NOW(), NOW())
    SQL
  end

  # A raw item on the referral whose facility is +facility+, with a received
  # event under the same facility, so only the item's facility differs from
  # the referral's.
  def insert_item(referral, facility)
    conn = ActiveRecord::Base.connection
    item_id = conn.select_value(<<~SQL)
      INSERT INTO corvid_referral_return_items
        (tenant_identifier, facility_identifier, referral_type, referral_id, kind, source_channel,
         recorded_by_identifier, created_at, updated_at)
      VALUES (#{conn.quote(TENANT)}, #{facility_sql(facility)}, 'Corvid::PrcReferral', #{referral.id},
              'order', 'fax', #{conn.quote(STAFF)}, NOW(), NOW())
      RETURNING id
    SQL
    conn.execute(<<~SQL)
      INSERT INTO corvid_referral_return_item_events
        (tenant_identifier, facility_identifier, referral_return_item_id, status, occurred_at,
         actor_identifier, source_document_token, match_identifier_kinds, rejection_reason, created_at, updated_at)
      VALUES (#{conn.quote(TENANT)}, #{facility_sql(facility)}, #{item_id}, 'received', #{conn.quote(T0)},
              #{conn.quote(STAFF)}, #{conn.quote(DOC)}, ARRAY['name','date_of_birth']::varchar[], NULL, NOW(), NOW())
    SQL
    Corvid::ReferralReturnItem.find(item_id)
  end

  def assert_indeterminate(&block)
    assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail, &block)
  end

  # -- an event whose facility is not its item's ----------------------------

  { "another facility" => OTHER_FACILITY, "no facility" => nil }.each do |label, facility|
    test "an event under #{label} than its item makes receipt_facts raise IndeterminateTrail" do
      with_tenant(TENANT) do
        item = record_received(build_referral)
        insert_event(item, facility)
        assert_indeterminate { Corvid::ReferralReturnItems.receipt_facts(item) }
      end
    end

    test "an event under #{label} than its item makes return_item_receipt raise IndeterminateTrail" do
      with_tenant(TENANT) do
        referral = build_referral
        insert_event(record_received(referral), facility)
        assert_indeterminate { Corvid::ReferralFulfilment.return_item_receipt(referral, kind: "order") }
      end
    end
  end

  # -- an item whose facility is not its referral's -------------------------

  { "another facility" => OTHER_FACILITY, "no facility" => nil }.each do |label, facility|
    test "an item under #{label} than its referral makes receipt_facts raise IndeterminateTrail" do
      with_tenant(TENANT) do
        item = insert_item(build_referral, facility)
        assert_indeterminate { Corvid::ReferralReturnItems.receipt_facts(item) }
      end
    end

    test "an item under #{label} than its referral makes return_item_receipt raise IndeterminateTrail" do
      with_tenant(TENANT) do
        referral = build_referral
        insert_item(referral, facility)
        assert_indeterminate { Corvid::ReferralFulfilment.return_item_receipt(referral, kind: "order") }
      end
    end

    test "an item under #{label} than its referral makes return_items raise IndeterminateTrail" do
      with_tenant(TENANT) do
        referral = build_referral
        insert_item(referral, facility)
        assert_indeterminate { Corvid::ReferralFulfilment.return_items(referral) }
      end
    end
  end

  # -- record! --------------------------------------------------------------

  test "record! takes no facility argument and writes nothing when given one" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_raises(ArgumentError) do
        Corvid::ReferralReturnItems.record!(
          referral, kind: "order", source_channel: "fax", status: "expected", occurred_at: T0,
                    actor_identifier: STAFF, facility_identifier: OTHER_FACILITY
        )
      end
      assert_equal 0, Corvid::ReferralReturnItem.unscoped.where(referral_id: referral.id).count
    end
  end

  test "record! copies the referral's facility onto the item and its first event" do
    with_tenant(TENANT) do
      item = record_received(build_referral)
      assert_equal FACILITY, item.reload.facility_identifier
      assert_equal [ FACILITY ], item.events.map(&:facility_identifier)
    end
  end
end
