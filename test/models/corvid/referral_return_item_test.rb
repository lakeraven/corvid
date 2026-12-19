# frozen_string_literal: true

require "test_helper"

# corvid#1004: a referral holds return items, each order or document the
# outside provider sends back for it. The item row records what it is and how
# it came in; its status lives in the append-only event trail. Codes and
# tokens only (ADR 0003), immutable, tenant-scoped, and attachable to any
# known referral class without any PRC state.
class Corvid::ReferralReturnItemTest < ActiveSupport::TestCase
  TENANT = "tnt_1004"
  FACILITY = "fac_1004"
  STAFF = "staff_1004_1"

  def build_referral(suffix = "a")
    kase = Corvid::Case.create!(patient_identifier: "pt_1004_#{suffix}", facility_identifier: FACILITY)
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_#{suffix}", facility_identifier: FACILITY)
  end

  def item_attrs(referral, overrides = {})
    { referral: referral, facility_identifier: FACILITY, kind: "order", source_channel: "fax",
      recorded_by_identifier: STAFF }.merge(overrides)
  end

  def create_item(referral, overrides = {})
    Corvid::ReferralReturnItem.create!(item_attrs(referral, overrides))
  end

  def raw_item_row(referral, overrides = {})
    now = Time.current
    { tenant_identifier: TENANT, facility_identifier: FACILITY, referral_type: "Corvid::PrcReferral",
      referral_id: referral.id, kind: "order", source_channel: "fax", recorded_by_identifier: STAFF,
      created_at: now, updated_at: now }.merge(overrides)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  REFUSED_RECORDERS = [ "\u200B", "\u2060", "\uFEFF", "\u00A0", "\u00AD", "\t", " staff_1", "staff 1" ].freeze
  ACCEPTED_RECORDERS = %w[staff_1004_1 pr_01HK8B7Z9XCQVG3F8N5K0R4MWC].freeze

  # -- constants and schema -------------------------------------------------

  test "kind and source channel codes are exactly the contract's lists" do
    assert_equal %w[order consult_note result], Corvid::ReferralReturnItem::KINDS
    assert_equal %w[fax portal fhir staff_entry], Corvid::ReferralReturnItem::SOURCE_CHANNELS
  end

  test "only known referral classes are accepted" do
    assert_equal %w[Corvid::PrcReferral], Corvid::ReferralReturnItem::REFERRAL_TYPES
  end

  test "table is corvid_referral_return_items with exactly the pinned columns" do
    assert_equal "corvid_referral_return_items", Corvid::ReferralReturnItem.table_name
    expected = %w[id tenant_identifier facility_identifier referral_type referral_id kind source_channel
                  recorded_by_identifier created_at updated_at]
    assert_equal expected.sort, Corvid::ReferralReturnItem.column_names.sort
  end

  test "there is no free-text column, so no new PHI surface" do
    names = Corvid::ReferralReturnItem.column_names
    %w[note reason_text name comment description detail text value dob mrn].each do |word|
      assert names.none? { |n| n.include?(word) }, "column containing #{word.inspect} found in #{names.inspect}"
    end
  end

  test "includes TenantScoped" do
    assert_includes Corvid::ReferralReturnItem.ancestors, Corvid::TenantScoped
  end

  # -- recording ------------------------------------------------------------

  test "an item records kind, channel and recorder on a referral" do
    with_tenant(TENANT) do
      referral = build_referral
      item = create_item(referral, kind: "consult_note", source_channel: "portal").reload

      assert_equal TENANT, item.tenant_identifier
      assert_equal "Corvid::PrcReferral", item.referral_type
      assert_equal referral.id, item.referral_id
      assert_equal referral, item.referral
      assert_equal "consult_note", item.kind
      assert_equal "portal", item.source_channel
      assert_equal STAFF, item.recorded_by_identifier
    end
  end

  test "every kind and source channel is accepted" do
    with_tenant(TENANT) do
      referral = build_referral
      Corvid::ReferralReturnItem::KINDS.each { |k| assert create_item(referral, kind: k).persisted? }
      Corvid::ReferralReturnItem::SOURCE_CHANNELS.each do |c|
        assert create_item(referral, source_channel: c).persisted?
      end
    end
  end

  test "an unknown kind or source channel is invalid and not saved" do
    with_tenant(TENANT) do
      referral = build_referral
      bad_kind = Corvid::ReferralReturnItem.new(item_attrs(referral, kind: "phone_answer"))
      bad_channel = Corvid::ReferralReturnItem.new(item_attrs(referral, source_channel: "carrier_pigeon"))
      refute bad_kind.save
      refute bad_channel.save
      assert bad_kind.errors[:kind].any?
      assert bad_channel.errors[:source_channel].any?
      assert_equal 0, Corvid::ReferralReturnItem.count
    end
  end

  test "a blank recorder is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ nil, "", "   " ].each do |blank|
        item = Corvid::ReferralReturnItem.new(item_attrs(referral, recorded_by_identifier: blank))
        refute item.save, "recorder #{blank.inspect} should be refused"
        assert item.errors[:recorded_by_identifier].any?
      end
      assert_equal 0, Corvid::ReferralReturnItem.count
    end
  end

  test "a recorder that is blank including Unicode whitespace is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      [ "\u00A0", "\u3000", "\t\n" ].each do |blank|
        item = Corvid::ReferralReturnItem.new(item_attrs(referral, recorded_by_identifier: blank))
        refute item.save, "recorder #{blank.inspect} should be refused"
        assert item.errors[:recorded_by_identifier].any?
      end
      assert_equal 0, Corvid::ReferralReturnItem.count
    end
  end

  test "the recorder format is the event's opaque ASCII actor format" do
    assert_equal(/\A[A-Za-z0-9][A-Za-z0-9_.:\-]{0,127}\z/, Corvid::ReferralReturnItem::RECORDER_FORMAT)
    assert_equal Corvid::ReferralReturnItemEvent::ACTOR_FORMAT, Corvid::ReferralReturnItem::RECORDER_FORMAT
  end

  test "a recorder that is not an opaque ASCII identifier is refused" do
    with_tenant(TENANT) do
      referral = build_referral
      REFUSED_RECORDERS.each do |recorder|
        item = Corvid::ReferralReturnItem.new(item_attrs(referral, recorded_by_identifier: recorder))
        refute item.save, "recorder #{recorder.inspect} should be refused"
        assert item.errors[:recorded_by_identifier].any?, "recorder #{recorder.inspect}: #{item.errors.full_messages.inspect}"
      end
      assert_equal 0, Corvid::ReferralReturnItem.count

      ACCEPTED_RECORDERS.each do |recorder|
        assert create_item(referral, recorded_by_identifier: recorder).persisted?, "recorder #{recorder.inspect}"
      end
    end
  end

  test "the database refuses a recorder that is not an opaque ASCII identifier" do
    with_tenant(TENANT) do
      referral = build_referral
      REFUSED_RECORDERS.each do |recorder|
        assert_db_rejects do
          Corvid::ReferralReturnItem.insert_all([ raw_item_row(referral, recorded_by_identifier: recorder) ])
        end
      end
      assert_equal 0, Corvid::ReferralReturnItem.count

      Corvid::ReferralReturnItem.insert_all(
        ACCEPTED_RECORDERS.map { |recorder| raw_item_row(referral, recorded_by_identifier: recorder) }
      )
      assert_equal ACCEPTED_RECORDERS.size, Corvid::ReferralReturnItem.count
    end
  end

  test "an item needs a referral" do
    with_tenant(TENANT) do
      item = Corvid::ReferralReturnItem.new(item_attrs(nil))
      refute item.save
      assert item.errors[:referral].any?
    end
  end

  test "a referral type outside the allowlist is invalid" do
    with_tenant(TENANT) do
      kase = Corvid::Case.create!(patient_identifier: "pt_1004_type", facility_identifier: FACILITY)
      item = Corvid::ReferralReturnItem.new(item_attrs(kase))
      assert_equal "Corvid::Case", item.referral_type
      refute item.save
      assert item.errors[:referral_type].any? || item.errors[:referral].any?, item.errors.full_messages.inspect
      assert_equal 0, Corvid::ReferralReturnItem.count
    end
  end

  test "no PRC state is needed: a draft referral with only a case and identifier takes an item" do
    with_tenant(TENANT) do
      referral = build_referral
      assert_equal "draft", referral.status
      assert_nil referral.authorization_number
      assert create_item(referral).persisted?
    end
  end

  # -- associations ---------------------------------------------------------

  test "the referral lists its return items" do
    with_tenant(TENANT) do
      referral = build_referral
      first = create_item(referral)
      second = create_item(referral, kind: "result")
      assert_equal [ first.id, second.id ].sort, referral.return_items.pluck(:id).sort
    end
  end

  test "a referral with return items cannot be destroyed" do
    with_tenant(TENANT) do
      referral = build_referral
      create_item(referral)
      refute referral.destroy
      assert Corvid::PrcReferral.exists?(referral.id)
      assert_equal 1, Corvid::ReferralReturnItem.count
    end
  end

  test "an item's events are ordered by id" do
    with_tenant(TENANT) do
      referral = build_referral
      item = create_item(referral)
      t0 = Time.utc(2026, 12, 1, 15)
      ids = [ "expected", "rejected" ].each_with_index.map do |status, i|
        Corvid::ReferralReturnItemEvent.create!(
          referral_return_item_id: item.id, facility_identifier: FACILITY, status: status,
          occurred_at: t0 + i.minutes, actor_identifier: STAFF,
          rejection_reason: status == "rejected" ? "illegible" : nil
        ).id
      end
      assert_equal ids, item.reload.events.map(&:id)
      assert_equal Corvid::ReferralReturnItemEvent, item.events.klass
    end
  end

  # -- immutability ---------------------------------------------------------

  test "an item cannot be edited or deleted" do
    with_tenant(TENANT) do
      item = create_item(build_referral)
      before = item.reload.attributes

      assert_equal false, item.update(kind: "result")
      assert_equal false, Corvid::ReferralReturnItem.find(item.id).destroy
      assert_equal before, Corvid::ReferralReturnItem.find(item.id).attributes
    end
  end

  test "a persisted item refuses update_columns and update_column" do
    with_tenant(TENANT) do
      item = create_item(build_referral)
      before = Corvid::ReferralReturnItem.find(item.id).attributes

      assert_raises(ActiveRecord::ReadOnlyRecord) { item.update_columns(kind: "result") }
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        Corvid::ReferralReturnItem.find(item.id).update_column(:source_channel, "portal")
      end
      assert_equal before, Corvid::ReferralReturnItem.find(item.id).attributes
    end
  end

  test "a persisted item refuses delete and the row stays" do
    with_tenant(TENANT) do
      item = create_item(build_referral)
      before = Corvid::ReferralReturnItem.find(item.id).attributes

      assert_raises(ActiveRecord::ReadOnlyRecord) { item.delete }
      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::ReferralReturnItem.find(item.id).delete }
      assert Corvid::ReferralReturnItem.exists?(item.id)
      assert_equal before, Corvid::ReferralReturnItem.find(item.id).attributes
    end
  end

  test "a persisted item refuses touch, with and without attribute names" do
    with_tenant(TENANT) do
      item = create_item(build_referral)
      before = Corvid::ReferralReturnItem.find(item.id).attributes

      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::ReferralReturnItem.find(item.id).touch }
      assert_raises(ActiveRecord::ReadOnlyRecord) { Corvid::ReferralReturnItem.find(item.id).touch(:created_at) }
      assert_equal before, Corvid::ReferralReturnItem.find(item.id).attributes
    end
  end

  test "a persisted item refuses increment! and decrement! and the row is unchanged" do
    with_tenant(TENANT) do
      item = create_item(build_referral)
      before = Corvid::ReferralReturnItem.find(item.id).attributes

      %i[increment! decrement!].each do |method|
        assert_raises(ActiveRecord::ReadOnlyRecord, method.to_s) do
          ActiveRecord::Base.transaction(requires_new: true) do
            Corvid::ReferralReturnItem.find(item.id).public_send(method, :referral_id)
          end
        end
      end
      assert_equal before, Corvid::ReferralReturnItem.find(item.id).attributes
    end
  end

  # -- referral foreign key -------------------------------------------------

  test "the database refuses an item whose referral_id names no referral" do
    with_tenant(TENANT) do
      missing_id = Corvid::PrcReferral.unscoped.maximum(:id).to_i + 1_000_000
      conn = ActiveRecord::Base.connection
      assert_raises(ActiveRecord::InvalidForeignKey) do
        ActiveRecord::Base.transaction(requires_new: true) do
          conn.execute(<<~SQL)
            INSERT INTO corvid_referral_return_items
              (tenant_identifier, facility_identifier, referral_type, referral_id, kind, source_channel,
               recorded_by_identifier, created_at, updated_at)
            VALUES (#{conn.quote(TENANT)}, #{conn.quote(FACILITY)}, 'Corvid::PrcReferral', #{missing_id}, 'order', 'fax',
                    #{conn.quote(STAFF)}, NOW(), NOW())
          SQL
        end
      end
      assert_equal 0, Corvid::ReferralReturnItem.unscoped.where(referral_id: missing_id).count
    end
  end

  test "the database refuses to delete a referral that has a return item" do
    with_tenant(TENANT) do
      referral = build_referral
      create_item(referral)
      assert_raises(ActiveRecord::InvalidForeignKey) do
        ActiveRecord::Base.transaction(requires_new: true) { referral.delete }
      end
      assert Corvid::PrcReferral.exists?(referral.id)
      assert_equal 1, Corvid::ReferralReturnItem.where(referral_id: referral.id).count
    end
  end

  # -- invalid encoding -----------------------------------------------------

  test "a recorder with invalid UTF-8 is a validation error, not an ArgumentError" do
    with_tenant(TENANT) do
      referral = build_referral
      recorder = "staff\xFF".dup.force_encoding("UTF-8")
      refute recorder.valid_encoding?

      item = Corvid::ReferralReturnItem.new(item_attrs(referral, recorded_by_identifier: recorder))
      refute item.valid?
      assert item.errors[:recorded_by_identifier].any?, item.errors.full_messages.inspect

      error = assert_raises(ActiveRecord::RecordInvalid) { create_item(referral, recorded_by_identifier: recorder) }
      assert error.record.errors[:recorded_by_identifier].any?
      assert_equal 0, Corvid::ReferralReturnItem.count
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's items are invisible" do
    with_tenant("tnt_1004_a") { create_item(build_referral("iso")) }

    with_tenant("tnt_1004_b") do
      assert_equal 0, Corvid::ReferralReturnItem.count
      assert_empty Corvid::ReferralReturnItem.all.to_a
    end
    with_tenant("tnt_1004_a") { assert_equal 1, Corvid::ReferralReturnItem.count }
  end

  test "an item takes the current tenant when none is given" do
    with_tenant(TENANT) { assert_equal TENANT, create_item(build_referral).tenant_identifier }
  end

  test "an item whose tenant differs from its referral's tenant is invalid" do
    referral = nil
    with_tenant("tnt_1004_a") { referral = build_referral("xt") }

    with_tenant("tnt_1004_b") do
      item = Corvid::ReferralReturnItem.new(item_attrs(referral))
      refute item.valid?
      assert item.errors[:referral].any?, item.errors.full_messages.inspect
    end
  end
end
