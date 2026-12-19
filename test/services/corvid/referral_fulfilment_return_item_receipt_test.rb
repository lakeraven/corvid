# frozen_string_literal: true

require "test_helper"

# corvid#1004: one answer to "did the outside provider's order/document
# arrive?" for every asker (front desk, referral API, patient status view).
# Received only when an item of that kind currently stands at received,
# accepted or completed; an expected item is visible as "expected, not
# received"; nothing, or only rejected items, is "not received". Return
# items never move the referral's fulfilment status.
class Corvid::ReferralFulfilmentReturnItemReceiptTest < ActiveSupport::TestCase
  TENANT = "tnt_1004"
  FACILITY = "fac_1004"
  STAFF = "staff_1004_1"
  T0 = Time.utc(2026, 12, 1, 15, 0, 0)

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_1004_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_#{suffix}", facility_identifier: FACILITY)
  end

  def evidence_for(status)
    case status
    when "received" then { source_document_token: "dc_01JF1004000000000000000RCP", match_identifier_kinds: %w[name date_of_birth] }
    when "rejected" then { rejection_reason: "needs_resend" }
    else {}
    end
  end

  def record(referral, status:, at: T0, kind: "order")
    Corvid::ReferralReturnItems.record!(
      referral, kind: kind, source_channel: "fax", status: status, occurred_at: at,
                actor_identifier: STAFF, **evidence_for(status)
    )
  end

  def transition(item, to, at:)
    Corvid::ReferralReturnItems.transition!(item, to: to, occurred_at: at, actor_identifier: STAFF, **evidence_for(to))
  end

  def receipt(referral, kind: "order")
    Corvid::ReferralFulfilment.return_item_receipt(referral, kind: kind)
  end

  def assert_not_received(answer, label: "not received")
    assert_equal false, answer.received?
    assert_equal label, answer.label
    assert_nil answer.received_at
  end

  test "no items is not received" do
    with_tenant(TENANT) { assert_not_received(receipt(build_referral)) }
  end

  test "an expected item is expected, not received" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "expected")
      assert_not_received(receipt(referral), label: "expected, not received")
    end
  end

  test "a received item is received at its received time" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "received", at: T0 + 5.minutes)
      answer = receipt(referral)
      assert_equal true, answer.received?
      assert_equal "received", answer.label
      assert_equal T0 + 5.minutes, answer.received_at
    end
  end

  test "an item that was expected and then received is received" do
    with_tenant(TENANT) do
      referral = build_referral
      item = record(referral, status: "expected")
      transition(item, "received", at: T0 + 1.hour)
      answer = receipt(referral)
      assert answer.received?
      assert_equal T0 + 1.hour, answer.received_at
    end
  end

  test "accepted and completed items still count as received" do
    with_tenant(TENANT) do
      accepted_ref = build_referral("acc")
      item = record(accepted_ref, status: "received", at: T0)
      transition(item, "accepted", at: T0 + 1.minute)
      assert receipt(accepted_ref).received?
      assert_equal T0, receipt(accepted_ref).received_at

      completed_ref = build_referral("cmp")
      item = record(completed_ref, status: "received", at: T0)
      transition(item, "accepted", at: T0 + 1.minute)
      transition(item, "completed", at: T0 + 2.minutes)
      assert receipt(completed_ref).received?
      assert_equal "received", receipt(completed_ref).label
      assert_equal T0, receipt(completed_ref).received_at
    end
  end

  test "received_at is the earliest among the items that stand received" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "received", at: T0 + 2.hours)
      record(referral, status: "received", at: T0 + 1.hour)
      later = record(referral, status: "received", at: T0 + 3.hours)
      transition(later, "accepted", at: T0 + 4.hours)
      assert_equal T0 + 1.hour, receipt(referral).received_at
    end
  end

  test "a received item later rejected does not count, nor does its received time" do
    with_tenant(TENANT) do
      referral = build_referral
      rejected = record(referral, status: "received", at: T0)
      transition(rejected, "rejected", at: T0 + 1.minute)
      assert_not_received(receipt(referral))

      record(referral, status: "received", at: T0 + 1.hour)
      assert_equal T0 + 1.hour, receipt(referral).received_at
    end
  end

  test "deleting the rejection of a received item is refused and the order stays not received" do
    with_tenant(TENANT) do
      referral = build_referral
      item = record(referral, status: "received", at: T0)
      rejected_event = Corvid::ReferralReturnItems.transition!(
        item, to: "rejected", occurred_at: T0 + 1.minute, actor_identifier: STAFF, rejection_reason: "wrong_patient"
      )
      assert_not_received(receipt(referral))

      assert_raises(ActiveRecord::ReadOnlyRecord) { rejected_event.delete }
      assert Corvid::ReferralReturnItemEvent.exists?(rejected_event.id)
      assert_equal "rejected", Corvid::ReferralReturnItems.status(item)
      assert_not_received(receipt(referral))
    end
  end

  test "only rejected items is not received" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "rejected")
      item = record(referral, status: "expected")
      transition(item, "rejected", at: T0 + 1.minute)
      assert_not_received(receipt(referral))
    end
  end

  test "a received item outweighs an expected one of the same kind" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "expected")
      record(referral, status: "received", at: T0 + 1.minute)
      assert_equal "received", receipt(referral).label
    end
  end

  test "receipt is per kind" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "received", kind: "result")
      record(referral, status: "expected", kind: "consult_note")

      assert_not_received(receipt(referral, kind: "order"))
      assert_equal "received", receipt(referral, kind: "result").label
      assert_equal "expected, not received", receipt(referral, kind: "consult_note").label
    end
  end

  test "receipt is per referral" do
    with_tenant(TENANT) do
      received_ref = build_referral("r1")
      other_ref = build_referral("r2")
      record(received_ref, status: "received")
      assert receipt(received_ref).received?
      assert_not_received(receipt(other_ref))
    end
  end

  test "another tenant's referral raises RecordNotFound rather than answering" do
    referral_a = nil
    with_tenant("tnt_1004_a") do
      referral_a = build_referral("iso")
      record(referral_a, status: "received")
      assert receipt(referral_a).received?
    end

    with_tenant("tnt_1004_b") do
      assert_raises(ActiveRecord::RecordNotFound) { receipt(referral_a) }
    end
  end

  # -- kind -----------------------------------------------------------------

  test "a kind outside the return item kinds raises ArgumentError" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "received")
      [ "orders", nil, "" ].each do |kind|
        assert_raises(ArgumentError, "kind #{kind.inspect} should be refused") { receipt(referral, kind: kind) }
      end
    end
  end

  test "the Symbol :order answers exactly as \"order\" does" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "received", at: T0 + 5.minutes)
      by_symbol = receipt(referral, kind: :order)
      by_string = receipt(referral, kind: "order")
      assert by_symbol.received?
      assert_equal T0 + 5.minutes, by_symbol.received_at
      assert_equal by_string, by_symbol
    end
  end

  # -- indeterminate trails -------------------------------------------------

  def item_with_raw_trail(referral, statuses)
    item = Corvid::ReferralReturnItem.create!(
      referral: referral, facility_identifier: FACILITY, kind: "order", source_channel: "fax",
      recorded_by_identifier: STAFF
    )
    now = Time.current
    rows = statuses.each_with_index.map do |status, i|
      { tenant_identifier: TENANT, facility_identifier: FACILITY, referral_return_item_id: item.id,
        status: status, occurred_at: T0 + i.minutes, actor_identifier: STAFF, source_document_token: nil,
        match_identifier_kinds: [], rejection_reason: nil, created_at: now, updated_at: now }
        .merge(evidence_for(status))
    end
    Corvid::ReferralReturnItemEvent.insert_all(rows) if rows.any?
    item
  end

  {
    "expected then accepted, never received" => %w[expected accepted],
    "received, rejected, then accepted" => %w[received rejected accepted],
    "no events at all" => []
  }.each do |label, trail|
    test "an order with #{label} raises IndeterminateTrail rather than answering" do
      with_tenant(TENANT) do
        referral = build_referral
        item_with_raw_trail(referral, trail)
        assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { receipt(referral, kind: "order") }
      end
    end
  end

  test "an order whose trail holds an event under another tenant raises IndeterminateTrail" do
    with_tenant(TENANT) do
      referral = build_referral
      item = record(referral, status: "received", at: T0)
      conn = ActiveRecord::Base.connection
      conn.execute(<<~SQL)
        INSERT INTO corvid_referral_return_item_events
          (tenant_identifier, facility_identifier, referral_return_item_id, status, occurred_at,
           actor_identifier, source_document_token, match_identifier_kinds, rejection_reason, created_at, updated_at)
        VALUES (#{conn.quote('tnt_1004_other')}, #{conn.quote(FACILITY)}, #{item.id}, 'rejected',
                #{conn.quote(T0 + 1.minute)}, #{conn.quote(STAFF)}, NULL, ARRAY[]::varchar[], 'wrong_patient',
                NOW(), NOW())
      SQL
      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { receipt(referral, kind: "order") }
    end
  end

  # A raw SQL insert of an item on the referral, stored under another tenant,
  # with a valid received event under that tenant. Each row meets every check
  # constraint; only the tenant differs from the referral's.
  def insert_foreign_tenant_item(referral, kind:)
    conn = ActiveRecord::Base.connection
    item_id = conn.select_value(<<~SQL)
      INSERT INTO corvid_referral_return_items
        (tenant_identifier, facility_identifier, referral_type, referral_id, kind, source_channel,
         recorded_by_identifier, created_at, updated_at)
      VALUES (#{conn.quote('tnt_1004_other')}, #{conn.quote(FACILITY)}, 'Corvid::PrcReferral', #{referral.id},
              #{conn.quote(kind)}, 'fax', #{conn.quote(STAFF)}, NOW(), NOW())
      RETURNING id
    SQL
    conn.execute(<<~SQL)
      INSERT INTO corvid_referral_return_item_events
        (tenant_identifier, facility_identifier, referral_return_item_id, status, occurred_at,
         actor_identifier, source_document_token, match_identifier_kinds, rejection_reason, created_at, updated_at)
      VALUES (#{conn.quote('tnt_1004_other')}, #{conn.quote(FACILITY)}, #{item_id}, 'received', #{conn.quote(T0)},
              #{conn.quote(STAFF)}, #{conn.quote('dc_01JF1004000000000000000FTN')},
              ARRAY['name','date_of_birth']::varchar[], NULL, NOW(), NOW())
    SQL
    item_id
  end

  test "an item on the referral under another tenant makes return_items raise IndeterminateTrail" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "expected", kind: "result")
      insert_foreign_tenant_item(referral, kind: "order")

      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { Corvid::ReferralFulfilment.return_items(referral) }
    end
  end

  test "an item on the referral under another tenant makes return_item_receipt raise IndeterminateTrail" do
    with_tenant(TENANT) do
      referral = build_referral
      insert_foreign_tenant_item(referral, kind: "consult_note")

      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { receipt(referral, kind: "consult_note") }
    end
  end

  test "an order whose trail steps back in time raises IndeterminateTrail rather than answering" do
    with_tenant(TENANT) do
      referral = build_referral
      item = record(referral, status: "expected", at: T0)
      Corvid::ReferralReturnItemEvent.create!(
        { referral_return_item_id: item.id, facility_identifier: FACILITY, status: "received",
          occurred_at: T0 - 30.days, actor_identifier: STAFF }.merge(evidence_for("received"))
      )
      assert_equal %w[expected received], item.reload.events.map(&:status)

      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { receipt(referral, kind: "order") }
    end
  end

  test "an order whose steps share one time still answers" do
    with_tenant(TENANT) do
      referral = build_referral
      item = record(referral, status: "expected", at: T0)
      transition(item, "received", at: T0)
      answer = receipt(referral, kind: "order")
      assert answer.received?
      assert_equal T0, answer.received_at
    end
  end

  test "the received statuses are the service's own list, not a copy" do
    assert_same Corvid::ReferralReturnItems::RECEIVED_STATUSES, Corvid::ReferralFulfilment::RETURN_ITEM_RECEIVED_STATUSES
  end

  test "a legal trail written raw still answers" do
    with_tenant(TENANT) do
      referral = build_referral
      item_with_raw_trail(referral, %w[expected received accepted])
      answer = receipt(referral, kind: "order")
      assert answer.received?
      assert_equal T0 + 1.minute, answer.received_at
    end
  end

  test "every asker gets an equal answer" do
    with_tenant(TENANT) do
      referral = build_referral
      record(referral, status: "received")
      answers = 3.times.map { receipt(referral) }
      assert_equal 1, answers.map { |a| [ a.label, a.received?, a.received_at ] }.uniq.size
    end
  end

  test "return_items lists the referral's items oldest first" do
    with_tenant(TENANT) do
      referral = build_referral
      first = record(referral, status: "expected")
      second = record(referral, status: "received", kind: "result")
      record(build_referral("other"), status: "expected")
      assert_equal [ first.id, second.id ], Corvid::ReferralFulfilment.return_items(referral).map(&:id)
    end
  end

  test "recording return items never changes fulfilment status or billability" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_equal "awaiting_report", Corvid::ReferralFulfilment.status(referral)

      item = record(referral, status: "received")
      transition(item, "accepted", at: T0 + 1.minute)
      transition(item, "completed", at: T0 + 2.minutes)
      assert_equal "awaiting_report", Corvid::ReferralFulfilment.status(referral)
      refute Corvid::ReferralFulfilment.billable_for_delivered_care?(referral)

      Corvid::ReferralFulfilment.record_external_report!(
        referral, source: "receiving_specialist", outcome: "not_delivered", reported_at: T0 + 3.minutes
      )
      record(referral, status: "received", kind: "consult_note", at: T0 + 4.minutes)
      assert_equal "not_delivered", Corvid::ReferralFulfilment.status(referral)
      refute Corvid::ReferralFulfilment.billable_for_delivered_care?(referral)
    end
  end
end
