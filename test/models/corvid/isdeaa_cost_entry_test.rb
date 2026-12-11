# frozen_string_literal: true

require "test_helper"

# corvid#122 (slice 1): CSC and 105(l) lease cost entries are append-only rows with
# integer-cent amounts; nil amount means unknown, never zero.
class Corvid::IsdeaaCostEntryTest < ActiveSupport::TestCase
  TENANT = "tnt_122"
  OTHER_TENANT = "tnt_122_other"
  FAC_A = "fac_122_a"
  FAC_B = "fac_122_b"
  PRG_A = "prg_122_a"
  PRG_B = "prg_122_b"
  STAFF = "staff_122_1"

  PERIOD_START = Date.new(2026, 1, 1)
  PERIOD_END = Date.new(2026, 1, 31)

  def build_entry(**attrs)
    Corvid::IsdeaaCostEntry.new(
      {
        cost_type: "csc",
        program_identifier: PRG_A,
        period_start: PERIOD_START,
        period_end: PERIOD_END,
        amount_cents: 1_250,
        source_note: "synthetic csc note",
        recorded_by_identifier: STAFF
      }.merge(attrs)
    )
  end

  def record(**attrs)
    build_entry(**attrs).tap(&:save!)
  end

  def assert_db_rejects(&block)
    assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
  end

  def raw_row(overrides = {})
    {
      tenant_identifier: TENANT,
      cost_type: "csc",
      program_identifier: PRG_A,
      facility_identifier: nil,
      period_start: PERIOD_START,
      period_end: PERIOD_END,
      amount_cents: 1_250,
      source_note: "raw row note",
      recorded_by_identifier: STAFF,
      corrects_entry_id: nil
    }.merge(overrides)
  end

  def refused?
    result = yield
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError
    true
  end

  # -- constants and schema -------------------------------------------------

  test "cost types are exactly csc and lease_105l" do
    assert_equal %w[csc lease_105l], Corvid::IsdeaaCostEntry::COST_TYPES
  end

  test "table is corvid_isdeaa_cost_entries with the pinned columns" do
    assert_equal "corvid_isdeaa_cost_entries", Corvid::IsdeaaCostEntry.table_name
    expected = %w[
      id tenant_identifier facility_identifier program_identifier cost_type
      period_start period_end amount_cents source_note recorded_by_identifier
      corrects_entry_id created_at updated_at
    ]
    assert_equal expected.sort, Corvid::IsdeaaCostEntry.column_names.sort
  end

  test "amount_cents column is nullable bigint" do
    col = Corvid::IsdeaaCostEntry.columns_hash.fetch("amount_cents")
    assert_equal :integer, col.type
    assert_equal 8, col.limit
    assert_equal true, col.null
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::IsdeaaCostEntry.first
    end
  end

  # -- cost_type ------------------------------------------------------------

  test "csc and lease_105l cost types are accepted" do
    with_tenant(TENANT) do
      assert record(cost_type: "csc", program_identifier: PRG_A).persisted?
      assert record(
        cost_type: "lease_105l", facility_identifier: FAC_A, program_identifier: nil
      ).persisted?
    end
  end

  test "an unknown cost_type is invalid and not saved" do
    with_tenant(TENANT) do
      entry = build_entry(cost_type: "overhead")
      refute entry.save
      assert entry.errors[:cost_type].any?
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  test "the database rejects an unknown cost_type" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::IsdeaaCostEntry.insert_all([ raw_row(cost_type: "overhead") ]) }
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      Corvid::IsdeaaCostEntry.insert_all([ raw_row ])
      assert_equal 1, Corvid::IsdeaaCostEntry.count
    end
  end

  # -- csc requires program; lease requires facility ------------------------

  test "csc requires a non-blank program_identifier" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        entry = build_entry(cost_type: "csc", program_identifier: blank)
        refute entry.save, "program #{blank.inspect} should be refused"
        assert entry.errors[:program_identifier].any?
      end
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  test "csc allows a blank facility_identifier" do
    with_tenant(TENANT) do
      entry = record(cost_type: "csc", program_identifier: PRG_A, facility_identifier: nil)
      assert_nil entry.facility_identifier
      entry = record(cost_type: "csc", program_identifier: PRG_A, facility_identifier: FAC_A)
      assert_equal FAC_A, entry.facility_identifier
    end
  end

  test "lease_105l requires a non-blank facility_identifier" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        entry = build_entry(
          cost_type: "lease_105l", facility_identifier: blank, program_identifier: nil
        )
        refute entry.save, "facility #{blank.inspect} should be refused"
        assert entry.errors[:facility_identifier].any?
      end
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  test "lease_105l allows a blank program_identifier" do
    with_tenant(TENANT) do
      entry = record(cost_type: "lease_105l", facility_identifier: FAC_A, program_identifier: nil)
      assert_nil entry.program_identifier
    end
  end

  # -- period dates ---------------------------------------------------------

  test "period_start and period_end are required" do
    with_tenant(TENANT) do
      %i[period_start period_end].each do |attr|
        entry = build_entry(attr => nil)
        refute entry.save, "#{attr} nil should be refused"
        assert entry.errors[attr].any?
      end
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  test "period_end must be on or after period_start" do
    with_tenant(TENANT) do
      entry = build_entry(period_start: Date.new(2026, 2, 1), period_end: Date.new(2026, 1, 31))
      refute entry.save
      assert entry.errors[:period_end].any? || entry.errors[:period_start].any?
    end
  end

  test "string periods must be ISO YYYY-MM-DD calendar dates" do
    with_tenant(TENANT) do
      [ "2026-02-30", "03/04/2026", "2026-1-5", "not a date", "   " ].each do |bad|
        entry = build_entry(period_start: bad, period_end: PERIOD_END)
        refute entry.valid?, "period_start #{bad.inspect} should be refused"
        assert entry.errors[:period_start].any?
        entry = build_entry(period_start: PERIOD_START, period_end: bad)
        refute entry.valid?, "period_end #{bad.inspect} should be refused"
        assert entry.errors[:period_end].any?
      end

      entry = build_entry(period_start: "2026-01-01", period_end: "2026-01-31")
      assert entry.valid?, entry.errors.full_messages.inspect
      assert_equal Date.new(2026, 1, 1), entry.period_start
      assert_equal Date.new(2026, 1, 31), entry.period_end
    end
  end

  test "Date periods are accepted" do
    with_tenant(TENANT) do
      entry = build_entry(period_start: PERIOD_START, period_end: PERIOD_END)
      assert entry.valid?, entry.errors.full_messages.inspect
    end
  end

  test "Time DateTime Integer and other values are refused for periods" do
    with_tenant(TENANT) do
      invalid = [ Time.utc(2026, 1, 1), DateTime.new(2026, 1, 1), 20_260_101, true, [] ]
      invalid.each do |value|
        entry = build_entry(period_start: value)
        refute entry.valid?, "period_start #{value.class} should be refused"
        assert entry.errors[:period_start].any?
        saved = nil
        assert_nothing_raised { saved = entry.save }
        assert_equal false, saved
      end
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  # -- amount_cents ---------------------------------------------------------

  test "nil amount_cents is allowed and means unknown" do
    with_tenant(TENANT) do
      entry = record(amount_cents: nil)
      entry.reload
      assert_nil entry.amount_cents
    end
  end

  test "non-integer amount_cents values are validation errors" do
    with_tenant(TENANT) do
      rejects = [ 1_250.0, BigDecimal("1250"), "1250", "12.50", :twelve ]
      rejects.each do |bad|
        entry = build_entry(amount_cents: bad)
        refute entry.valid?, "#{bad.inspect} should be refused"
        assert entry.errors[:amount_cents].any?
        saved = nil
        assert_nothing_raised { saved = entry.save }
        assert_equal false, saved
      end
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  test "amount_cents must be non-negative and within bigint range" do
    with_tenant(TENANT) do
      entry = record(amount_cents: 0)
      assert_equal 0, entry.amount_cents

      max = 9_223_372_036_854_775_807
      entry = record(amount_cents: max)
      assert_equal max, entry.amount_cents

      too_big = build_entry(amount_cents: max + 1)
      refute too_big.save
      assert too_big.errors[:amount_cents].any?

      negative = build_entry(amount_cents: -1)
      refute negative.save
      assert negative.errors[:amount_cents].any?
    end
  end

  test "the database rejects a negative amount_cents" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::IsdeaaCostEntry.insert_all([ raw_row(amount_cents: -1) ]) }
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  # -- source_note and recorded_by ------------------------------------------

  test "source_note is required non-blank after strip and at most 500 characters" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        entry = build_entry(source_note: blank)
        refute entry.save
        assert entry.errors[:source_note].any?
      end

      long = "x" * 501
      entry = build_entry(source_note: long)
      refute entry.save
      assert entry.errors[:source_note].any?

      entry = record(source_note: "  trimmed note  ")
      assert_equal "trimmed note", entry.source_note
    end
  end

  test "recorded_by_identifier is required and non-blank" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        entry = build_entry(recorded_by_identifier: blank)
        refute entry.save
        assert entry.errors[:recorded_by_identifier].any?
      end
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  test "the database rejects a missing recorded_by_identifier" do
    with_tenant(TENANT) do
      assert_db_rejects { Corvid::IsdeaaCostEntry.insert_all([ raw_row(recorded_by_identifier: nil) ]) }
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  # -- append-only ----------------------------------------------------------

  test "a persisted entry cannot be updated" do
    with_tenant(TENANT) do
      entry = record(amount_cents: 100)

      assert refused? { entry.update(amount_cents: 200) }
      assert refused? { entry.update!(source_note: "changed") }
      entry.amount_cents = 300
      assert refused? { entry.save }

      fresh = Corvid::IsdeaaCostEntry.find(entry.id)
      assert_equal 100, fresh.amount_cents
      assert_equal "synthetic csc note", fresh.source_note
    end
  end

  test "a persisted entry cannot be destroyed" do
    with_tenant(TENANT) do
      entry = record

      assert refused? { entry.destroy }
      assert refused? { entry.destroy! }
      assert Corvid::IsdeaaCostEntry.exists?(entry.id)
    end
  end

  # -- corrections ----------------------------------------------------------

  test "a correction is a new entry that names the one it corrects and leaves it unchanged" do
    with_tenant(TENANT) do
      original = record(amount_cents: 100, source_note: "original")
      snapshot = original.reload.attributes

      correction = record(
        amount_cents: 150,
        source_note: "correction",
        period_start: Date.new(2026, 2, 1),
        period_end: Date.new(2026, 2, 28),
        program_identifier: PRG_B,
        facility_identifier: FAC_A,
        corrects_entry: original
      )

      assert_equal original.id, correction.corrects_entry_id
      assert_equal snapshot, original.reload.attributes
    end
  end

  test "corrects_entry must be the same cost_type" do
    with_tenant(TENANT) do
      lease = record(cost_type: "lease_105l", facility_identifier: FAC_A, program_identifier: nil)
      correction = build_entry(cost_type: "csc", program_identifier: PRG_A, corrects_entry: lease)
      refute correction.save
      assert correction.errors[:corrects_entry].any?
    end
  end

  test "a correction naming an entry in another tenant is refused on corrects_entry" do
    other = nil
    with_tenant(OTHER_TENANT) { other = record(program_identifier: PRG_A) }

    with_tenant(TENANT) do
      correction = build_entry(corrects_entry: other)
      refute correction.save
      assert correction.errors[:corrects_entry].any?
    end
  end

  test "cross-tenant correction id gives the same error as a missing id" do
    other = nil
    with_tenant(OTHER_TENANT) { other = record(program_identifier: PRG_A) }
    missing_id = other.id + 100_000

    with_tenant(TENANT) do
      foreign = build_entry(corrects_entry_id: other.id)
      refute foreign.valid?
      foreign_errors = foreign.errors.to_hash

      missing = build_entry(corrects_entry_id: missing_id)
      refute missing.valid?
      assert_equal foreign_errors, missing.errors.to_hash
    end
  end

  test "an entry can be corrected at most once" do
    with_tenant(TENANT) do
      original = record
      record(corrects_entry: original, amount_cents: 2_000, source_note: "first fix")

      second = build_entry(corrects_entry: original, source_note: "second fix")
      refute second.save
      assert second.errors[:corrects_entry].any?
    end
  end

  test "the database rejects a second row correcting the same entry" do
    with_tenant(TENANT) do
      original = record
      Corvid::IsdeaaCostEntry.insert_all([ raw_row(corrects_entry_id: original.id, source_note: "via sql") ])

      assert_db_rejects do
        Corvid::IsdeaaCostEntry.insert_all!(
          [ raw_row(corrects_entry_id: original.id, source_note: "duplicate fix", amount_cents: 99) ]
        )
      end
      assert_equal 2, Corvid::IsdeaaCostEntry.count
    end
  end

  test "the database rejects a correction row naming an entry in another tenant" do
    original = nil
    with_tenant(TENANT) { original = record(program_identifier: PRG_A) }

    with_tenant(OTHER_TENANT) do
      assert_db_rejects do
        Corvid::IsdeaaCostEntry.insert_all(
          [ raw_row(
            tenant_identifier: OTHER_TENANT,
            corrects_entry_id: original.id,
            source_note: "cross-tenant fix"
          ) ]
        )
      end
      assert_equal 0, Corvid::IsdeaaCostEntry.count
    end
  end

  test "the database rejects a correction row whose cost_type differs from the target" do
    with_tenant(TENANT) do
      csc_original = record(cost_type: "csc", program_identifier: PRG_A)
      assert_db_rejects do
        Corvid::IsdeaaCostEntry.insert_all(
          [ raw_row(
            cost_type: "lease_105l",
            facility_identifier: FAC_A,
            program_identifier: nil,
            corrects_entry_id: csc_original.id,
            source_note: "cross-type fix"
          ) ]
        )
      end
      assert_equal 1, Corvid::IsdeaaCostEntry.count
    end
  end

  test "the database accepts a same-tenant same-type raw correction" do
    with_tenant(TENANT) do
      original = record(amount_cents: 80, source_note: "original row")
      Corvid::IsdeaaCostEntry.insert_all(
        [ raw_row(corrects_entry_id: original.id, source_note: "raw correction", amount_cents: 90) ]
      )
      assert_equal 2, Corvid::IsdeaaCostEntry.count
    end
  end

  # -- identifier normalization ---------------------------------------------

  test "csc stores a blank facility_identifier as nil" do
    with_tenant(TENANT) do
      [ "", "   " ].each do |blank|
        entry = record(cost_type: "csc", program_identifier: PRG_A, facility_identifier: blank)
        entry.reload
        assert_nil entry.facility_identifier, "facility #{blank.inspect} should be stored as nil"
      end
    end
  end

  test "lease_105l stores a blank program_identifier as nil" do
    with_tenant(TENANT) do
      [ "", "   " ].each do |blank|
        entry = record(
          cost_type: "lease_105l", facility_identifier: FAC_A, program_identifier: blank
        )
        entry.reload
        assert_nil entry.program_identifier, "program #{blank.inspect} should be stored as nil"
      end
    end
  end

  test "program facility and recorded_by identifiers are stripped before save" do
    with_tenant(TENANT) do
      entry = record(
        cost_type: "csc",
        program_identifier: " prg_122_a ",
        facility_identifier: " fac_122_a ",
        recorded_by_identifier: " staff_122_1 "
      )
      assert_equal PRG_A, entry.program_identifier
      assert_equal FAC_A, entry.facility_identifier
      assert_equal STAFF, entry.recorded_by_identifier
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's entries are invisible" do
    with_tenant(OTHER_TENANT) { record(program_identifier: PRG_A) }

    with_tenant(TENANT) do
      assert_equal 0, Corvid::IsdeaaCostEntry.count
      assert_empty Corvid::IsdeaaCostEntry.all.to_a
    end
  end

  test "entries take the current tenant when none is given on create" do
    with_tenant(TENANT) do
      assert_equal TENANT, record.tenant_identifier
    end
  end
end
