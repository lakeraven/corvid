# frozen_string_literal: true

require "test_helper"

# corvid#1004: return items hang off a referral of a type in
# ReferralReturnItem::REFERRAL_TYPES. Anything else (a case, a return item,
# nil) is a caller error, not a referral with nothing on it, so it raises
# ArgumentError instead of answering "not received" or listing nothing, and
# record! writes no row for it.
class Corvid::ReferralReturnItemsReferralArgumentTest < ActiveSupport::TestCase
  TENANT = "tnt_1004"
  FACILITY = "fac_1004"
  STAFF = "staff_1004_1"
  T0 = Time.utc(2026, 12, 1, 15, 0, 0)

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_1004_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_#{suffix}", facility_identifier: FACILITY)
  end

  def record(referral)
    Corvid::ReferralReturnItems.record!(
      referral, kind: "order", source_channel: "fax", status: "expected", occurred_at: T0, actor_identifier: STAFF
    )
  end

  def non_referrals
    referral = build_referral
    item = record(referral)
    { "a case" => referral.case, "a return item" => item, "nil" => nil }
  end

  def row_counts
    [ Corvid::ReferralReturnItem.unscoped.count, Corvid::ReferralReturnItemEvent.unscoped.count ]
  end

  test "return_item_receipt refuses anything that is not a referral rather than answering" do
    with_tenant(TENANT) do
      non_referrals.each do |label, value|
        assert_raises(ArgumentError, "#{label} should be refused") do
          Corvid::ReferralFulfilment.return_item_receipt(value, kind: "order")
        end
      end
    end
  end

  test "return_items refuses anything that is not a referral rather than listing" do
    with_tenant(TENANT) do
      non_referrals.each do |label, value|
        assert_raises(ArgumentError, "#{label} should be refused") { Corvid::ReferralFulfilment.return_items(value) }
      end
    end
  end

  test "record! on a case raises ArgumentError and writes no row" do
    with_tenant(TENANT) do
      kase = build_referral.case
      before = row_counts
      assert_raises(ArgumentError) { record(kase) }
      assert_equal before, row_counts
    end
  end

  test "record! on nil raises ArgumentError and writes no row" do
    with_tenant(TENANT) do
      before = row_counts
      assert_raises(ArgumentError) { record(nil) }
      assert_equal before, row_counts
    end
  end

  test "record! on a return item raises ArgumentError and writes no row" do
    with_tenant(TENANT) do
      item = record(build_referral)
      before = row_counts
      assert_raises(ArgumentError) { record(item) }
      assert_equal before, row_counts
    end
  end
end
