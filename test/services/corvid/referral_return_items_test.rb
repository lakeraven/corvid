# frozen_string_literal: true

require "test_helper"

# corvid#1004: Corvid::ReferralReturnItems is the only writer of return items
# and their status trail. It enforces the allowed transitions and the receipt
# rule (an attached document matched by a person on two distinct identifier
# kinds), writes atomically, and never reads or needs PRC eligibility,
# authorization or PRC status.
class Corvid::ReferralReturnItemsTest < ActiveSupport::TestCase
  TENANT = "tnt_1004"
  FACILITY = "fac_1004"
  STAFF = "staff_1004_1"
  T0 = Time.utc(2026, 12, 1, 15, 0, 0)
  DOC = "doc_fax_1004_svc"

  STATUSES = %w[expected received accepted completed rejected].freeze
  ALLOWED = {
    "expected" => %w[received rejected],
    "received" => %w[accepted rejected],
    "accepted" => %w[completed],
    "completed" => [],
    "rejected" => []
  }.freeze
  # How to reach each status from a fresh record!, through allowed steps only.
  PATHS = {
    "expected" => %w[expected],
    "received" => %w[received],
    "accepted" => %w[received accepted],
    "completed" => %w[received accepted completed],
    "rejected" => %w[rejected]
  }.freeze

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_1004_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_#{suffix}", facility_identifier: FACILITY)
  end

  def evidence_for(status)
    case status
    when "received" then { source_document_token: DOC, match_identifier_kinds: %w[name date_of_birth] }
    when "rejected" then { rejection_reason: "illegible" }
    else {}
    end
  end

  def record(referral, status:, at: T0, kind: "order", channel: "fax", actor: STAFF, **evidence)
    Corvid::ReferralReturnItems.record!(
      referral, kind: kind, source_channel: channel, status: status, occurred_at: at,
                actor_identifier: actor, **evidence_for(status).merge(evidence)
    )
  end

  def transition(item, to, at:, actor: STAFF, **evidence)
    Corvid::ReferralReturnItems.transition!(
      item, to: to, occurred_at: at, actor_identifier: actor, **evidence_for(to).merge(evidence)
    )
  end

  def item_in(referral, state)
    path = PATHS.fetch(state)
    item = record(referral, status: path.first, at: T0)
    path.drop(1).each_with_index { |status, i| transition(item, status, at: T0 + (i + 1).minutes) }
    item
  end

  def event_count
    Corvid::ReferralReturnItemEvent.count
  end

  # -- record! --------------------------------------------------------------

  test "record! creates the item and its first event from the referral" do
    with_tenant(TENANT) do
      referral = build_referral
      item = record(referral, status: "received", kind: "result", channel: "portal")

      assert_kind_of Corvid::ReferralReturnItem, item
      assert item.persisted?
      item.reload
      assert_equal TENANT, item.tenant_identifier
      assert_equal FACILITY, item.facility_identifier
      assert_equal referral, item.referral
      assert_equal "result", item.kind
      assert_equal "portal", item.source_channel
      assert_equal STAFF, item.recorded_by_identifier

      assert_equal 1, item.events.count
      event = item.events.first
      assert_equal "received", event.status
      assert_equal T0, event.occurred_at
      assert_equal STAFF, event.actor_identifier
      assert_equal DOC, event.source_document_token
      assert_equal %w[name date_of_birth], event.match_identifier_kinds
      assert_equal TENANT, event.tenant_identifier
      assert_equal FACILITY, event.facility_identifier
    end
  end

  %w[expected received rejected].each do |first|
    test "record! accepts #{first} as the first status" do
      with_tenant(TENANT) do
        item = record(build_referral, status: first)
        assert_equal first, Corvid::ReferralReturnItems.status(item)
      end
    end
  end

  %w[accepted completed].each do |first|
    test "record! refuses #{first} as the first status and writes nothing" do
      with_tenant(TENANT) do
        referral = build_referral
        assert_raises(Corvid::ReferralReturnItems::InvalidTransition) { record(referral, status: first) }
        assert_equal 0, Corvid::ReferralReturnItem.count
        assert_equal 0, event_count
      end
    end
  end

  test "record! refuses an unknown first status and writes nothing" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_raises(Corvid::ReferralReturnItems::InvalidTransition, ActiveRecord::RecordInvalid) do
        record(referral, status: "arrived_by_phone")
      end
      assert_equal 0, Corvid::ReferralReturnItem.count
      assert_equal 0, event_count
    end
  end

  # -- every from -> to pair ------------------------------------------------

  STATUSES.product(STATUSES).each do |from, to|
    allowed = ALLOWED.fetch(from).include?(to)

    test "transition #{from} -> #{to} is #{allowed ? 'allowed' : 'refused'}" do
      with_tenant(TENANT) do
        item = item_in(build_referral, from)
        before = event_count
        at = T0 + 1.hour

        if allowed
          event = transition(item, to, at: at)
          assert_kind_of Corvid::ReferralReturnItemEvent, event
          assert event.persisted?
          assert_equal to, event.status
          assert_equal before + 1, event_count
          assert_equal to, Corvid::ReferralReturnItems.status(item)
        else
          assert_raises(Corvid::ReferralReturnItems::InvalidTransition) { transition(item, to, at: at) }
          assert_equal before, event_count
          assert_equal from, Corvid::ReferralReturnItems.status(item)
        end
      end
    end
  end

  test "transition! locks the item row before appending" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "expected")
      sql = []
      callback = ->(*, payload) { sql << payload[:sql] }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        transition(item, "received", at: T0 + 1.minute)
      end
      assert sql.any? { |q| q.include?("corvid_referral_return_items") && q.include?("FOR UPDATE") },
             "expected a SELECT ... FOR UPDATE on corvid_referral_return_items, got #{sql.inspect}"
    end
  end

  # -- the receipt rule -----------------------------------------------------

  REFUSED_RECEIPTS = {
    "no identifier kinds" => { match_identifier_kinds: [] },
    "one identifier kind" => { match_identifier_kinds: %w[name] },
    "the same kind twice" => { match_identifier_kinds: %w[name name] },
    "an unknown identifier kind" => { match_identifier_kinds: %w[name ssn] },
    "no source document" => { source_document_token: nil },
    "a blank source document" => { source_document_token: "" },
    "a nil actor" => { actor: nil },
    "a blank actor" => { actor: "  " }
  }.freeze

  REFUSED_RECEIPTS.each do |label, overrides|
    test "record! as received with #{label} raises RecordInvalid and leaves no item" do
      with_tenant(TENANT) do
        referral = build_referral
        assert_raises(ActiveRecord::RecordInvalid) { record(referral, status: "received", **overrides) }
        assert_equal 0, Corvid::ReferralReturnItem.count
        assert_equal 0, event_count
      end
    end

    test "transition! to received with #{label} raises RecordInvalid and the item stays expected" do
      with_tenant(TENANT) do
        item = record(build_referral, status: "expected")
        assert_raises(ActiveRecord::RecordInvalid) { transition(item, "received", at: T0 + 1.minute, **overrides) }
        assert_equal 1, event_count
        assert_equal "expected", Corvid::ReferralReturnItems.status(item)
        assert_nil Corvid::ReferralReturnItems.received_at(item)
      end
    end
  end

  test "received with two distinct known identifier kinds is accepted" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "expected")
      event = transition(item, "received", at: T0 + 1.minute, match_identifier_kinds: %w[medical_record_number phone])
      assert_equal %w[medical_record_number phone], event.reload.match_identifier_kinds
      assert_equal "received", Corvid::ReferralReturnItems.status(item)
    end
  end

  test "identifier values are not accepted, only kinds" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_raises(ArgumentError) { record(referral, status: "received", patient_name: "SYNTHETIC,PATIENT") }
      assert_equal 0, Corvid::ReferralReturnItem.count

      item = record(referral, status: "expected")
      assert_raises(ArgumentError) { transition(item, "received", at: T0 + 1.minute, date_of_birth: "1970-01-01") }
      assert_equal 1, event_count
    end
  end

  test "a failed record! leaves no item row behind (one transaction)" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_raises(ActiveRecord::RecordInvalid) { record(referral, status: "rejected", rejection_reason: "lost") }
      assert_equal 0, Corvid::ReferralReturnItem.count
      assert_equal 0, event_count
      assert_empty referral.reload.return_items
    end
  end

  test "an event dated before the item's latest event is refused and nothing is written" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "received", at: T0 + 1.hour)
      assert_raises(ActiveRecord::RecordInvalid, Corvid::ReferralReturnItems::InvalidTransition) do
        transition(item, "accepted", at: T0)
      end
      assert_equal 1, event_count
      assert_equal "received", Corvid::ReferralReturnItems.status(item)
    end
  end

  test "a future-dated event is refused" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "expected")
      assert_raises(ActiveRecord::RecordInvalid) { transition(item, "rejected", at: Time.current + 1.hour) }
      assert_equal 1, event_count
    end
  end

  # -- read side ------------------------------------------------------------

  test "status is the latest event's status" do
    with_tenant(TENANT) do
      item = item_in(build_referral, "completed")
      assert_equal "completed", Corvid::ReferralReturnItems.status(item)
      assert_equal %w[received accepted completed], item.reload.events.map(&:status)
    end
  end

  test "received_at is the received event's occurred_at, or nil" do
    with_tenant(TENANT) do
      referral = build_referral
      item = record(referral, status: "expected")
      assert_nil Corvid::ReferralReturnItems.received_at(item)

      transition(item, "received", at: T0 + 2.minutes)
      transition(item, "accepted", at: T0 + 3.minutes)
      assert_equal T0 + 2.minutes, Corvid::ReferralReturnItems.received_at(item)

      rejected = record(referral, status: "rejected")
      assert_nil Corvid::ReferralReturnItems.received_at(rejected)
    end
  end

  # -- no PRC eligibility, authorization or status needed ---------------------

  test "a fresh referral with only a case and identifier takes a full loop without PRC state" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_equal "draft", referral.status
      assert_nil referral.authorization_number
      assert_nil referral.eligibility_checklist
      assert_equal 0, Corvid::PrcEligibilityDecision.where(person_identifier: referral.case.patient_identifier).count
      fulfilment_before = Corvid::ReferralFulfilment.status(referral)

      item = item_in(referral, "completed")

      assert_equal "completed", Corvid::ReferralReturnItems.status(item)
      referral.reload
      assert_equal "draft", referral.status
      assert_nil referral.authorization_number
      assert_equal 0, Corvid::PrcEligibilityDecision.where(person_identifier: referral.case.patient_identifier).count
      assert_equal fulfilment_before, Corvid::ReferralFulfilment.status(referral)
    end
  end
end
