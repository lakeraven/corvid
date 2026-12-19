# frozen_string_literal: true

require "test_helper"

# corvid#1004: a return item's status history. Append-only and tenant-scoped.
# "received" needs evidence: an attached source document token and at least
# two distinct identifier KINDS a person checked (never their values). A
# rejected document is not attached. Each rule holds in the model and in the
# database, so a raw insert that skips the model is refused too.
class Corvid::ReferralReturnItemEventTest < ActiveSupport::TestCase
  TENANT = "tnt_1004"
  FACILITY = "fac_1004"
  STAFF = "staff_1004_1"
  T0 = Time.utc(2026, 12, 1, 15, 0, 0)
  DOC = "dc_01JF1004000000000000000EVT"

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_1004_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_#{suffix}", facility_identifier: FACILITY)
  end

  def build_item(referral = build_referral)
    Corvid::ReferralReturnItem.create!(
      referral: referral, facility_identifier: FACILITY, kind: "order", source_channel: "fax",
      recorded_by_identifier: STAFF
    )
  end

  def evidence_for(status)
    case status
    when "received" then { source_document_token: DOC, match_identifier_kinds: %w[name date_of_birth] }
    when "rejected" then { rejection_reason: "illegible" }
    else {}
    end
  end

  def event_attrs(item, status, overrides = {})
    { referral_return_item_id: item.id, facility_identifier: FACILITY, status: status, occurred_at: T0,
      actor_identifier: STAFF }.merge(evidence_for(status)).merge(overrides)
  end

  def build_event(item, status, overrides = {})
    Corvid::ReferralReturnItemEvent.new(event_attrs(item, status, overrides))
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(item, status, overrides = {})
    now = Time.current
    { tenant_identifier: TENANT, facility_identifier: FACILITY, referral_return_item_id: item.id,
      status: status, occurred_at: T0, actor_identifier: STAFF, source_document_token: nil,
      match_identifier_kinds: [], rejection_reason: nil, created_at: now, updated_at: now }
      .merge(evidence_for(status)).merge(overrides)
  end

  # A raw SQL insert of one event. Overrides are SQL fragments, so a value
  # the Ruby type cast would refuse or alter ('infinity', a nested ARRAY)
  # reaches the database as written.
  def raw_sql_event(item, status, sql_overrides = {})
    conn = ActiveRecord::Base.connection
    values = {
      tenant_identifier: conn.quote(TENANT), facility_identifier: conn.quote(FACILITY),
      referral_return_item_id: item.id.to_s, status: conn.quote(status), occurred_at: conn.quote(T0),
      actor_identifier: conn.quote(STAFF), source_document_token: "NULL",
      match_identifier_kinds: "ARRAY[]::varchar[]", rejection_reason: "NULL", created_at: "NOW()", updated_at: "NOW()"
    }
    case status
    when "received"
      values[:source_document_token] = conn.quote(DOC)
      values[:match_identifier_kinds] = "ARRAY['name','date_of_birth']::varchar[]"
    when "rejected"
      values[:rejection_reason] = conn.quote("illegible")
    end
    values.merge!(sql_overrides)
    conn.execute(<<~SQL)
      INSERT INTO corvid_referral_return_item_events (#{values.keys.join(', ')})
      VALUES (#{values.values.join(', ')})
    SQL
  end

  # -- constants and schema -------------------------------------------------

  test "status, rejection reason and identifier kind codes are exactly the contract's lists" do
    assert_equal %w[expected received accepted completed rejected], Corvid::ReferralReturnItemEvent::STATUSES
    assert_equal %w[wrong_patient illegible needs_resend], Corvid::ReferralReturnItemEvent::REJECTION_REASONS
    assert_equal %w[name date_of_birth medical_record_number address phone],
                 Corvid::ReferralReturnItemEvent::IDENTIFIER_KINDS
  end

  test "table is corvid_referral_return_item_events with exactly the pinned columns" do
    assert_equal "corvid_referral_return_item_events", Corvid::ReferralReturnItemEvent.table_name
    expected = %w[id tenant_identifier facility_identifier referral_return_item_id status occurred_at
                  actor_identifier source_document_token match_identifier_kinds rejection_reason
                  created_at updated_at]
    assert_equal expected.sort, Corvid::ReferralReturnItemEvent.column_names.sort
  end

  test "match_identifier_kinds is a string array defaulting to empty" do
    col = Corvid::ReferralReturnItemEvent.columns_hash.fetch("match_identifier_kinds")
    assert col.array, "match_identifier_kinds should be a Postgres array"
    assert_equal :string, col.type
    with_tenant(TENANT) do
      assert_equal [], Corvid::ReferralReturnItemEvent.new.match_identifier_kinds
    end
  end

  test "there is no free-text column, so no new PHI surface" do
    names = Corvid::ReferralReturnItemEvent.column_names
    %w[note reason_text name comment description detail text value dob mrn].each do |word|
      assert names.none? { |n| n.include?(word) }, "column containing #{word.inspect} found in #{names.inspect}"
    end
  end

  test "includes TenantScoped" do
    assert_includes Corvid::ReferralReturnItemEvent.ancestors, Corvid::TenantScoped
  end

  # -- validations ----------------------------------------------------------

  test "every status with its evidence is valid" do
    with_tenant(TENANT) do
      item = build_item
      Corvid::ReferralReturnItemEvent::STATUSES.each do |status|
        event = build_event(item, status)
        assert event.valid?, "#{status}: #{event.errors.full_messages.inspect}"
      end
    end
  end

  test "an unknown status is invalid" do
    with_tenant(TENANT) do
      event = build_event(build_item, "arrived_by_phone")
      refute event.valid?
      assert event.errors[:status].any?
    end
  end

  test "a blank actor is refused" do
    with_tenant(TENANT) do
      item = build_item
      [ nil, "", "   " ].each do |blank|
        event = build_event(item, "expected", actor_identifier: blank)
        refute event.save, "actor #{blank.inspect} should be refused"
        assert event.errors[:actor_identifier].any?
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "occurred_at is required and may not be in the future beyond five minutes" do
    with_tenant(TENANT) do
      item = build_item
      missing = build_event(item, "expected", occurred_at: nil)
      refute missing.valid?
      assert missing.errors[:occurred_at].any?

      future = build_event(item, "expected", occurred_at: Time.current + 10.minutes)
      refute future.valid?
      assert future.errors[:occurred_at].any?

      assert build_event(item, "expected", occurred_at: Time.current + 1.minute).valid?
    end
  end

  test "received needs a source document token" do
    with_tenant(TENANT) do
      item = build_item
      [ nil, "" ].each do |blank|
        event = build_event(item, "received", source_document_token: blank)
        refute event.valid?, "token #{blank.inspect} should be refused"
        assert event.errors[:source_document_token].any?
      end
    end
  end

  test "received needs at least two distinct known identifier kinds" do
    with_tenant(TENANT) do
      item = build_item
      [ [], %w[name], %w[name name], %w[name ssn], %w[patient_name date_of_birth] ].each do |kinds|
        event = build_event(item, "received", match_identifier_kinds: kinds)
        refute event.valid?, "kinds #{kinds.inspect} should be refused"
        assert event.errors[:match_identifier_kinds].any?
      end
      assert build_event(item, "received", match_identifier_kinds: %w[name date_of_birth]).valid?
      assert build_event(item, "received", match_identifier_kinds: %w[medical_record_number address phone]).valid?
    end
  end

  # A ULID's first character is 0-7: 26 base32 characters hold 130 bits and a
  # ULID is 128, so a first character of 8 or above is out of range.
  test "the source document token format is an ADR 0003 vault document token" do
    assert_equal(/\Adc_[0-7][0-9A-HJKMNP-TV-Z]{25}\z/, Corvid::ReferralReturnItemEvent::TOKEN_FORMAT)
  end

  REFUSED_TOKENS = [
    "\u00A0", "\t", " doc_x", "fax for river morgan.pdf", "DOC_X", "doc_",
    "doc_fax_1004_a",
    "river_Morgan_19800101",
    "mrn_00123456",
    "pt_01HK8B7Z9XCQVG3F8N5K0R4MWB",
    "dc_01hk8b7z9xcqvg3f8n5k0r4mwb",
    "dc_01HK8B7Z9XCQVG3F8N5K0R4MWI",
    "dc_01JF100400000000000000AAA",
    "dc_01JF1004000000000000000AAA\n",
    "dc_ZZZZZZZZZZZZZZZZZZZZZZZZZZ",
    "dc_81JF1004000000000000000AAA"
  ].freeze
  ACCEPTED_TOKENS = %w[dc_01JF1004000000000000000AAA dc_01HK8B7Z9XCQVG3F8N5K0R4MWE].freeze

  test "received refuses a source document token that is not a vault document token" do
    with_tenant(TENANT) do
      item = build_item
      REFUSED_TOKENS.each do |token|
        event = build_event(item, "received", source_document_token: token)
        refute event.valid?, "token #{token.inspect} should be refused"
        assert event.errors[:source_document_token].any?, "token #{token.inspect}: #{event.errors.full_messages.inspect}"
      end
      ACCEPTED_TOKENS.each do |token|
        event = build_event(item, "received", source_document_token: token)
        assert event.valid?, "token #{token.inspect}: #{event.errors.full_messages.inspect}"
      end
    end
  end

  test "an actor that is blank including Unicode whitespace is refused" do
    with_tenant(TENANT) do
      item = build_item
      [ "\u00A0", "\u3000", "\t\n" ].each do |blank|
        event = build_event(item, "expected", actor_identifier: blank)
        refute event.save, "actor #{blank.inspect} should be refused"
        assert event.errors[:actor_identifier].any?
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  REFUSED_ACTORS = [ "\u200B", "\u2060", "\uFEFF", "\u00A0", "\u00AD", "\t", " staff_1", "staff 1" ].freeze
  ACCEPTED_ACTORS = %w[staff_1004_1 pr_01HK8B7Z9XCQVG3F8N5K0R4MWC].freeze

  test "the actor format is an opaque ASCII identifier" do
    assert_equal(/\A[A-Za-z0-9][A-Za-z0-9_.:\-]{0,127}\z/, Corvid::ReferralReturnItemEvent::ACTOR_FORMAT)
  end

  test "an actor that is not an opaque ASCII identifier is refused" do
    with_tenant(TENANT) do
      item = build_item
      REFUSED_ACTORS.each do |actor|
        event = build_event(item, "expected", actor_identifier: actor)
        refute event.save, "actor #{actor.inspect} should be refused"
        assert event.errors[:actor_identifier].any?, "actor #{actor.inspect}: #{event.errors.full_messages.inspect}"
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count

      ACCEPTED_ACTORS.each do |actor|
        event = build_event(item, "expected", actor_identifier: actor)
        assert event.save, "actor #{actor.inspect}: #{event.errors.full_messages.inspect}"
      end
    end
  end

  test "match_identifier_kinds nil is a validation error, not a database error" do
    with_tenant(TENANT) do
      item = build_item
      %w[expected rejected].each do |status|
        error = assert_raises(ActiveRecord::RecordInvalid, "#{status} with nil kinds") do
          Corvid::ReferralReturnItemEvent.create!(event_attrs(item, status, match_identifier_kinds: nil))
        end
        assert error.record.errors[:match_identifier_kinds].any?, error.record.errors.full_messages.inspect
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "occurred_at may not be earlier than the floor" do
    assert_equal Time.utc(2000, 1, 1), Corvid::ReferralReturnItemEvent::OCCURRED_AT_FLOOR
    with_tenant(TENANT) do
      item = build_item
      [ Time.utc(1999, 12, 31, 23, 59, 59), Time.utc(1900, 1, 1) ].each do |early|
        event = build_event(item, "expected", occurred_at: early)
        refute event.valid?, "#{early.inspect} should be refused"
        assert event.errors[:occurred_at].any?
      end
      floor = build_event(item, "expected", occurred_at: Corvid::ReferralReturnItemEvent::OCCURRED_AT_FLOOR)
      assert floor.valid?, floor.errors.full_messages.inspect
    end
  end

  test "a string occurred_at must be a zoned ISO-8601 timestamp" do
    with_tenant(TENANT) do
      item = build_item
      [ "03/04/2026", "2026-12-01 15:00", "2026-12-01", "2026-12-01T15:00:00" ].each do |value|
        event = build_event(item, "expected", occurred_at: value)
        refute event.valid?, "#{value.inspect} should be refused"
        assert event.errors[:occurred_at].any?
      end
      [ "2026-12-01T15:00:00Z", "2026-12-01T08:00:00-07:00" ].each do |value|
        event = build_event(item, "expected", occurred_at: value)
        assert event.valid?, "#{value.inspect}: #{event.errors.full_messages.inspect}"
        assert_equal T0, event.occurred_at
      end
    end
  end

  test "occurred_at refuses a Date or Integer and accepts Time, TimeWithZone and DateTime" do
    with_tenant(TENANT) do
      item = build_item
      [ Date.new(2026, 12, 1), T0.to_i ].each do |value|
        event = build_event(item, "expected", occurred_at: value)
        refute event.valid?, "#{value.inspect} (#{value.class}) should be refused"
        assert event.errors[:occurred_at].any?
      end
      [ T0, T0.in_time_zone("America/Denver"), DateTime.new(2026, 12, 1, 15, 0, 0) ].each do |value|
        event = build_event(item, "expected", occurred_at: value)
        assert event.valid?, "#{value.inspect} (#{value.class}): #{event.errors.full_messages.inspect}"
      end
    end
  end

  test "rejected needs a known rejection reason" do
    with_tenant(TENANT) do
      item = build_item
      Corvid::ReferralReturnItemEvent::REJECTION_REASONS.each do |reason|
        assert build_event(item, "rejected", rejection_reason: reason).valid?
      end
      [ nil, "", "looked_wrong" ].each do |reason|
        event = build_event(item, "rejected", rejection_reason: reason)
        refute event.valid?, "reason #{reason.inspect} should be refused"
        assert event.errors[:rejection_reason].any?
      end
    end
  end

  test "a rejected document is not attached: no token and no match kinds" do
    with_tenant(TENANT) do
      item = build_item
      refute build_event(item, "rejected", source_document_token: DOC).valid?
      refute build_event(item, "rejected", match_identifier_kinds: %w[name date_of_birth]).valid?
    end
  end

  test "expected, accepted and completed carry no token, match kinds or rejection reason" do
    with_tenant(TENANT) do
      item = build_item
      %w[expected accepted completed].each do |status|
        refute build_event(item, status, source_document_token: DOC).valid?, "#{status} with token"
        refute build_event(item, status, match_identifier_kinds: %w[name date_of_birth]).valid?, "#{status} with kinds"
        refute build_event(item, status, rejection_reason: "illegible").valid?, "#{status} with reason"
      end
    end
  end

  # -- database constraints (bypass model validation) -----------------------

  test "the database accepts valid raw rows (the constraint tests are not vacuous)" do
    with_tenant(TENANT) do
      item = build_item
      Corvid::ReferralReturnItemEvent.insert_all(%w[expected received rejected].map { |s| raw_row(item, s) })
      assert_equal 3, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses received without a source document token" do
    with_tenant(TENANT) do
      item = build_item
      assert_db_rejects do
        Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, "received", source_document_token: nil) ])
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses received with fewer than two identifier kinds" do
    with_tenant(TENANT) do
      item = build_item
      [ [], %w[name] ].each do |kinds|
        assert_db_rejects do
          Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, "received", match_identifier_kinds: kinds) ])
        end
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses received with repeated identifier kinds" do
    with_tenant(TENANT) do
      item = build_item
      [ %w[name name], %w[phone phone phone] ].each do |kinds|
        assert_db_rejects do
          Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, "received", match_identifier_kinds: kinds) ])
        end
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count

      Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, "received", match_identifier_kinds: %w[name phone]) ])
      assert_equal 1, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses a source document token that is not a vault document token" do
    with_tenant(TENANT) do
      item = build_item
      REFUSED_TOKENS.each do |token|
        assert_db_rejects do
          Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, "received", source_document_token: token) ])
        end
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count

      Corvid::ReferralReturnItemEvent.insert_all(
        ACCEPTED_TOKENS.map { |token| raw_row(item, "received", source_document_token: token) }
      )
      assert_equal ACCEPTED_TOKENS.size, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses a tab-only actor" do
    with_tenant(TENANT) do
      item = build_item
      assert_db_rejects do
        Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, "expected", actor_identifier: "\t") ])
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses an actor that is not an opaque ASCII identifier" do
    with_tenant(TENANT) do
      item = build_item
      REFUSED_ACTORS.each do |actor|
        assert_db_rejects do
          Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, "expected", actor_identifier: actor) ])
        end
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count

      Corvid::ReferralReturnItemEvent.insert_all(
        ACCEPTED_ACTORS.map { |actor| raw_row(item, "expected", actor_identifier: actor) }
      )
      assert_equal ACCEPTED_ACTORS.size, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the raw SQL event helper writes a valid row (the SQL constraint tests are not vacuous)" do
    with_tenant(TENANT) do
      item = build_item
      %w[expected received rejected].each { |status| raw_sql_event(item, status) }
      raw_sql_event(item, "expected", occurred_at: "'2000-01-01 00:00:00'")
      assert_equal 4, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses an occurred_at of infinity or before 2000-01-01" do
    with_tenant(TENANT) do
      item = build_item
      [ "'infinity'", "'-infinity'", "'1999-12-31 23:59:59'", "'1900-01-01 00:00:00'" ].each do |value|
        assert_db_rejects { raw_sql_event(item, "expected", occurred_at: value) }
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses a multi-dimensional match_identifier_kinds" do
    with_tenant(TENANT) do
      item = build_item
      assert_db_rejects do
        raw_sql_event(item, "received", match_identifier_kinds: "ARRAY[['name','phone']]::varchar[]")
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses rejected without a reason, or with a document attached" do
    with_tenant(TENANT) do
      item = build_item
      assert_db_rejects do
        Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, "rejected", rejection_reason: nil) ])
      end
      assert_db_rejects do
        Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, "rejected", source_document_token: DOC) ])
      end
      assert_db_rejects do
        Corvid::ReferralReturnItemEvent.insert_all(
          [ raw_row(item, "rejected", match_identifier_kinds: %w[name date_of_birth]) ]
        )
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "the database refuses evidence on expected, accepted and completed" do
    with_tenant(TENANT) do
      item = build_item
      %w[expected accepted completed].each do |status|
        assert_db_rejects do
          Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, status, source_document_token: DOC) ])
        end
        assert_db_rejects do
          Corvid::ReferralReturnItemEvent.insert_all(
            [ raw_row(item, status, match_identifier_kinds: %w[name date_of_birth]) ]
          )
        end
        assert_db_rejects do
          Corvid::ReferralReturnItemEvent.insert_all([ raw_row(item, status, rejection_reason: "illegible") ])
        end
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  test "a raw SQL insert of an unmatched received event is refused" do
    with_tenant(TENANT) do
      item = build_item
      conn = ActiveRecord::Base.connection
      assert_db_rejects do
        conn.execute(<<~SQL)
          INSERT INTO corvid_referral_return_item_events
            (tenant_identifier, facility_identifier, referral_return_item_id, status, occurred_at,
             actor_identifier, source_document_token, match_identifier_kinds, created_at, updated_at)
          VALUES (#{conn.quote(TENANT)}, #{conn.quote(FACILITY)}, #{item.id}, 'received', NOW(),
                  #{conn.quote(STAFF)}, #{conn.quote(DOC)}, ARRAY['name']::varchar[], NOW(), NOW())
        SQL
      end
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  # -- append-only ----------------------------------------------------------

  test "an event cannot be edited or deleted" do
    with_tenant(TENANT) do
      event = Corvid::ReferralReturnItemEvent.create!(event_attrs(build_item, "expected"))
      before = event.reload.attributes

      assert_equal false, event.update(status: "completed")
      assert_equal false, Corvid::ReferralReturnItemEvent.find(event.id).destroy
      assert_equal before, Corvid::ReferralReturnItemEvent.find(event.id).attributes
    end
  end

  test "a persisted event refuses update_columns and update_column" do
    with_tenant(TENANT) do
      event = Corvid::ReferralReturnItemEvent.create!(event_attrs(build_item, "expected"))
      before = Corvid::ReferralReturnItemEvent.find(event.id).attributes

      assert_raises(ActiveRecord::ReadOnlyRecord) { event.update_columns(status: "completed") }
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        Corvid::ReferralReturnItemEvent.find(event.id).update_column(:actor_identifier, "staff_1004_2")
      end
      assert_equal before, Corvid::ReferralReturnItemEvent.find(event.id).attributes
    end
  end

  test "a persisted event refuses delete and the row stays" do
    with_tenant(TENANT) do
      event = Corvid::ReferralReturnItemEvent.create!(event_attrs(build_item, "expected"))
      before = Corvid::ReferralReturnItemEvent.find(event.id).attributes

      assert_raises(ActiveRecord::ReadOnlyRecord) { event.delete }
      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::ReferralReturnItemEvent.find(event.id).delete }
      assert Corvid::ReferralReturnItemEvent.exists?(event.id)
      assert_equal before, Corvid::ReferralReturnItemEvent.find(event.id).attributes
    end
  end

  test "a persisted event refuses touch, with and without attribute names" do
    with_tenant(TENANT) do
      event = Corvid::ReferralReturnItemEvent.create!(event_attrs(build_item, "expected"))
      before = Corvid::ReferralReturnItemEvent.find(event.id).attributes

      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::ReferralReturnItemEvent.find(event.id).touch }
      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::ReferralReturnItemEvent.find(event.id).touch(:created_at) }
      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::ReferralReturnItemEvent.find(event.id).touch(:occurred_at) }
      assert_equal before, Corvid::ReferralReturnItemEvent.find(event.id).attributes
    end
  end

  test "a persisted event refuses increment! and decrement! and the row is unchanged" do
    with_tenant(TENANT) do
      event = Corvid::ReferralReturnItemEvent.create!(event_attrs(build_item, "expected"))
      before = Corvid::ReferralReturnItemEvent.find(event.id).attributes

      %i[increment! decrement!].each do |method|
        assert_raises(ActiveRecord::ReadOnlyRecord, method.to_s) do
          ActiveRecord::Base.transaction(requires_new: true) do
            Corvid::ReferralReturnItemEvent.find(event.id).public_send(method, :referral_return_item_id)
          end
        end
      end
      assert_equal before, Corvid::ReferralReturnItemEvent.find(event.id).attributes
    end
  end

  # -- invalid encoding -----------------------------------------------------

  test "an actor with invalid UTF-8 is a validation error, not an ArgumentError" do
    with_tenant(TENANT) do
      item = build_item
      actor = "staff\xFF".dup.force_encoding("UTF-8")
      refute actor.valid_encoding?

      event = build_event(item, "expected", actor_identifier: actor)
      refute event.valid?
      assert event.errors[:actor_identifier].any?, event.errors.full_messages.inspect

      error = assert_raises(ActiveRecord::RecordInvalid) do
        Corvid::ReferralReturnItemEvent.create!(event_attrs(item, "expected", actor_identifier: actor))
      end
      assert error.record.errors[:actor_identifier].any?
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's events are invisible" do
    with_tenant("tnt_1004_a") do
      Corvid::ReferralReturnItemEvent.create!(event_attrs(build_item(build_referral("iso")), "expected"))
    end

    with_tenant("tnt_1004_b") do
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
      assert_empty Corvid::ReferralReturnItemEvent.all.to_a
    end
    with_tenant("tnt_1004_a") { assert_equal 1, Corvid::ReferralReturnItemEvent.count }
  end

  test "an event whose tenant differs from its item's tenant is refused" do
    item = nil
    with_tenant("tnt_1004_a") { item = build_item(build_referral("xt")) }

    with_tenant("tnt_1004_b") do
      attrs = event_attrs(item, "expected").except(:referral_return_item_id).merge(referral_return_item: item)
      event = Corvid::ReferralReturnItemEvent.new(attrs)
      refute event.save
      assert_includes event.errors[:referral_return_item], "must belong to the same tenant"
      assert_equal 0, Corvid::ReferralReturnItemEvent.count
    end
    with_tenant("tnt_1004_a") { assert_equal 0, Corvid::ReferralReturnItemEvent.count }
  end
end
