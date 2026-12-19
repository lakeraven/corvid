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
    when "received" then { source_document_token: "doc_fax_1004_rcpt", match_identifier_kinds: %w[name date_of_birth] }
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

  test "another tenant's received item never answers received" do
    referral_a = nil
    with_tenant("tnt_1004_a") do
      referral_a = build_referral("iso")
      record(referral_a, status: "received")
      assert receipt(referral_a).received?
    end

    with_tenant("tnt_1004_b") do
      answer =
        begin
          receipt(referral_a)
        rescue ActiveRecord::ActiveRecordError, Corvid::MissingTenantContextError
          nil
        end
      refute answer&.received?, "a cross-tenant lookup must not answer received"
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
