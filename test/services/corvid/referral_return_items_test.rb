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
  DOC = "dc_01JF1004000000000000000SVC"
  OTHER_TENANT = "tnt_1004_other"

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

  # An item and a raw event trail written straight to the table, bypassing
  # the service's transition rules (each row still meets the check constraints).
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

  # A raw SQL insert of a rejected event on the item under another tenant.
  # The row meets every check constraint; only its tenant differs.
  def insert_foreign_tenant_event(item, at:)
    conn = ActiveRecord::Base.connection
    conn.execute(<<~SQL)
      INSERT INTO corvid_referral_return_item_events
        (tenant_identifier, facility_identifier, referral_return_item_id, status, occurred_at,
         actor_identifier, source_document_token, match_identifier_kinds, rejection_reason, created_at, updated_at)
      VALUES (#{conn.quote(OTHER_TENANT)}, #{conn.quote(FACILITY)}, #{item.id}, 'rejected', #{conn.quote(at)},
              #{conn.quote(STAFF)}, NULL, ARRAY[]::varchar[], 'illegible', NOW(), NOW())
    SQL
  end

  def all_tenant_event_count(item)
    Corvid::ReferralReturnItemEvent.unscoped.where(referral_return_item_id: item.id).count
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
      assert_raises(Corvid::ReferralReturnItems::InvalidTransition) do
        record(referral, status: "arrived_by_phone")
      end
      assert_equal 0, Corvid::ReferralReturnItem.count
      assert_equal 0, event_count
    end
  end

  [ :accepted, :completed, "arrived_by_phone", "RECEIVED", "", nil ].each do |first|
    test "record! refuses #{first.inspect} as the first status with InvalidTransition and writes nothing" do
      with_tenant(TENANT) do
        referral = build_referral
        assert_raises(Corvid::ReferralReturnItems::InvalidTransition) { record(referral, status: first) }
        assert_equal 0, Corvid::ReferralReturnItem.count
        assert_equal 0, event_count
      end
    end
  end

  test "record! takes the Symbol :received with evidence like \"received\"" do
    with_tenant(TENANT) do
      item = record(build_referral, status: :received, **evidence_for("received"))
      assert_equal "received", Corvid::ReferralReturnItems.status(item)
      assert_equal T0, Corvid::ReferralReturnItems.received_at(item)
    end
  end

  test "transition! to an unknown status raises InvalidTransition without echoing the value" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "expected")
      error = assert_raises(Corvid::ReferralReturnItems::InvalidTransition) do
        transition(item, "SYNTHETIC,PATIENT 1970-01-01", at: T0 + 1.minute)
      end
      refute_includes error.message, "SYNTHETIC"
      refute_includes error.message, "1970"
      assert_equal 1, event_count
      assert_equal "expected", Corvid::ReferralReturnItems.status(item)
    end
  end

  test "record! with an occurred_at before the floor raises RecordInvalid and writes nothing" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_raises(ActiveRecord::RecordInvalid) { record(referral, status: "expected", at: Time.utc(1900, 1, 1)) }
      assert_equal 0, Corvid::ReferralReturnItem.count
      assert_equal 0, event_count
    end
  end

  test "transition! to rejected with nil match kinds treats nil as no kinds" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "expected")
      event = Corvid::ReferralReturnItems.transition!(
        item, to: "rejected", occurred_at: T0 + 1.minute, actor_identifier: STAFF,
              rejection_reason: "illegible", match_identifier_kinds: nil
      )
      assert event.persisted?
      assert_equal [], event.reload.match_identifier_kinds
      assert_equal "rejected", Corvid::ReferralReturnItems.status(item)
    end
  end

  test "transition! works on an item re-loaded from the database" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "expected")
      fresh = Corvid::ReferralReturnItem.find(item.id)
      transition(fresh, "received", at: T0 + 1.minute)
      transition(Corvid::ReferralReturnItem.find(item.id), "accepted", at: T0 + 2.minutes)
      assert_equal "accepted", Corvid::ReferralReturnItems.status(item)
      assert_equal 3, event_count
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
      assert_raises(Corvid::ReferralReturnItems::InvalidTransition) do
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

  test "received_at is nil once a received item is rejected" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "received", at: T0)
      assert_equal T0, Corvid::ReferralReturnItems.received_at(item)

      transition(item, "rejected", at: T0 + 1.minute, rejection_reason: "wrong_patient")
      assert_equal "rejected", Corvid::ReferralReturnItems.status(item)
      assert_nil Corvid::ReferralReturnItems.received_at(item)
    end
  end

  test "received_at answers for an item that stands received, accepted or completed" do
    with_tenant(TENANT) do
      referral = build_referral
      %w[received accepted completed].each do |state|
        assert_equal T0, Corvid::ReferralReturnItems.received_at(item_in(referral, state)), state
      end
    end
  end

  # -- only a return item is answered for -----------------------------------

  test "status, received_at and transition! refuse anything that is not a return item" do
    with_tenant(TENANT) do
      referral = build_referral
      item = record(referral, status: "expected")
      look_alike = Struct.new(:id).new(item.id)
      before = event_count

      [ look_alike, referral ].each do |other|
        assert_raises(ArgumentError, "status(#{other.class})") { Corvid::ReferralReturnItems.status(other) }
        assert_raises(ArgumentError, "received_at(#{other.class})") { Corvid::ReferralReturnItems.received_at(other) }
        assert_raises(ArgumentError, "transition!(#{other.class})") do
          Corvid::ReferralReturnItems.transition!(
            other, to: "rejected", occurred_at: T0 + 1.minute, actor_identifier: STAFF, rejection_reason: "illegible"
          )
        end
      end
      assert_equal before, event_count
      assert_equal "expected", Corvid::ReferralReturnItems.status(item)
    end
  end

  # -- indeterminate trails -------------------------------------------------

  test "IndeterminateTrail is a StandardError" do
    assert_operator Corvid::ReferralReturnItems::IndeterminateTrail, :<, StandardError
  end

  {
    "expected then accepted, never received" => %w[expected accepted],
    "received, rejected, then accepted" => %w[received rejected accepted],
    "no events at all" => []
  }.each do |label, trail|
    test "status raises IndeterminateTrail for an item with #{label}" do
      with_tenant(TENANT) do
        item = item_with_raw_trail(build_referral, trail)
        assert_equal trail, item.reload.events.map(&:status)
        assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { Corvid::ReferralReturnItems.status(item) }
      end
    end
  end

  test "status still answers for a legal trail written raw" do
    with_tenant(TENANT) do
      item = item_with_raw_trail(build_referral, %w[expected received accepted completed])
      assert_equal "completed", Corvid::ReferralReturnItems.status(item)
    end
  end

  # -- time order on read ---------------------------------------------------

  # An item whose events are created directly, each [status, occurred_at],
  # bypassing transition!'s time check (each row is individually valid).
  def item_with_timed_trail(referral, steps)
    item = Corvid::ReferralReturnItem.create!(
      referral: referral, facility_identifier: FACILITY, kind: "order", source_channel: "fax",
      recorded_by_identifier: STAFF
    )
    steps.each do |status, at|
      Corvid::ReferralReturnItemEvent.create!(
        { referral_return_item_id: item.id, facility_identifier: FACILITY, status: status, occurred_at: at,
          actor_identifier: STAFF }.merge(evidence_for(status))
      )
    end
    item
  end

  test "a trail with a step dated earlier than the step before it raises IndeterminateTrail on read" do
    with_tenant(TENANT) do
      item = item_with_timed_trail(build_referral, [ [ "expected", T0 ], [ "received", T0 - 30.days ] ])
      assert_equal %w[expected received], item.reload.events.map(&:status)

      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { Corvid::ReferralReturnItems.status(item) }
      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { Corvid::ReferralReturnItems.received_at(item) }
    end
  end

  test "a backwards-dated trail written raw raises IndeterminateTrail on read" do
    with_tenant(TENANT) do
      item = item_with_raw_trail(build_referral, %w[expected])
      now = Time.current
      Corvid::ReferralReturnItemEvent.insert_all([
        { tenant_identifier: TENANT, facility_identifier: FACILITY, referral_return_item_id: item.id,
          status: "received", occurred_at: T0 - 30.days, actor_identifier: STAFF, rejection_reason: nil,
          created_at: now, updated_at: now }.merge(evidence_for("received"))
      ])
      assert_equal %w[expected received], item.reload.events.map(&:status)

      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { Corvid::ReferralReturnItems.status(item) }
      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { Corvid::ReferralReturnItems.received_at(item) }
    end
  end

  test "steps at equal times remain a legal trail" do
    with_tenant(TENANT) do
      item = item_with_timed_trail(build_referral, [ [ "expected", T0 ], [ "received", T0 ], [ "accepted", T0 ] ])
      assert_equal "accepted", Corvid::ReferralReturnItems.status(item)
      assert_equal T0, Corvid::ReferralReturnItems.received_at(item)
    end
  end

  # -- invalid encoding -----------------------------------------------------

  test "record! with an actor in invalid UTF-8 raises RecordInvalid and writes nothing" do
    with_tenant(TENANT) do
      referral = build_referral
      actor = "staff\xFF".dup.force_encoding("UTF-8")
      refute actor.valid_encoding?
      assert_raises(ActiveRecord::RecordInvalid) { record(referral, status: "expected", actor: actor) }
      assert_equal 0, Corvid::ReferralReturnItem.count
      assert_equal 0, event_count
    end
  end

  test "transition! with an actor in invalid UTF-8 raises RecordInvalid and the item stays expected" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "expected")
      actor = "staff\xFF".dup.force_encoding("UTF-8")
      assert_raises(ActiveRecord::RecordInvalid) { transition(item, "rejected", at: T0 + 1.minute, actor: actor) }
      assert_equal 1, event_count
      assert_equal "expected", Corvid::ReferralReturnItems.status(item)
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "transition! on another tenant's item raises RecordNotFound and writes nothing" do
    item = nil
    with_tenant("tnt_1004_a") { item = record(build_referral("xt"), status: "expected") }

    with_tenant("tnt_1004_b") do
      assert_raises(ActiveRecord::RecordNotFound) { transition(item, "received", at: T0 + 1.minute) }
      assert_equal 0, event_count
    end
    with_tenant("tnt_1004_a") do
      assert_equal 1, event_count
      assert_equal "expected", Corvid::ReferralReturnItems.status(item)
    end
  end

  test "status and received_at on another tenant's item raise RecordNotFound" do
    item = nil
    with_tenant("tnt_1004_a") { item = record(build_referral("xt"), status: "received") }

    with_tenant("tnt_1004_b") do
      assert_raises(ActiveRecord::RecordNotFound) { Corvid::ReferralReturnItems.status(item) }
      assert_raises(ActiveRecord::RecordNotFound) { Corvid::ReferralReturnItems.received_at(item) }
    end
  end

  test "a trail holding an event under another tenant raises IndeterminateTrail and takes no append" do
    with_tenant(TENANT) do
      item = record(build_referral, status: "received", at: T0)
      insert_foreign_tenant_event(item, at: T0 + 1.minute)
      assert_equal 2, all_tenant_event_count(item)

      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { Corvid::ReferralReturnItems.status(item) }
      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) { Corvid::ReferralReturnItems.received_at(item) }
      assert_raises(Corvid::ReferralReturnItems::IndeterminateTrail) do
        transition(item, "accepted", at: T0 + 2.minutes)
      end
      assert_equal 2, all_tenant_event_count(item)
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
