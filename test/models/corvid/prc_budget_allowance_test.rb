# frozen_string_literal: true

require "test_helper"

# corvid#609 (slice 1): a PRC budget allowance is a Corvid-owned, append-only
# record in integer cents. A correction is a new record, never an edit.
class Corvid::PrcBudgetAllowanceTest < ActiveSupport::TestCase
  TENANT = "tnt_609"
  OTHER_TENANT = "tnt_609_other"
  FAC_A = "fac_609_a"
  STAFF = "staff_609_1"
  FISCAL_YEAR = 2026
  MAX_CENTS = 9_223_372_036_854_775_807
  TABLE = "corvid_prc_budget_allowances"

  def allowance_attrs(**attrs)
    {
      facility_identifier: FAC_A,
      fiscal_year: FISCAL_YEAR,
      amount_cents: 10_000,
      currency_iso: "USD",
      recorded_by_identifier: STAFF,
      source_note: "synthetic allowance note"
    }.merge(attrs)
  end

  def build_allowance(**attrs)
    Corvid::PrcBudgetAllowance.new(allowance_attrs(**attrs))
  end

  def record(**attrs)
    build_allowance(**attrs).tap(&:save!)
  end

  def raw_row(overrides = {})
    now = Time.utc(2026, 1, 1, 12, 0, 0)
    {
      tenant_identifier: TENANT,
      facility_identifier: FAC_A,
      fiscal_year: FISCAL_YEAR,
      amount_cents: 10_000,
      currency_iso: "USD",
      recorded_by_identifier: STAFF,
      source_note: "raw row note",
      created_at: now,
      updated_at: now
    }.merge(overrides)
  end

  # Raw SQL, because the model refuses insert/insert_all.
  def raw_insert(row)
    conn = ActiveRecord::Base.connection
    columns = row.keys.map { |c| conn.quote_column_name(c) }.join(", ")
    values = row.values.map { |v| conn.quote(v) }.join(", ")
    conn.exec_insert("INSERT INTO #{TABLE} (#{columns}) VALUES (#{values})", "raw insert")
  end

  # The statement must be refused by a constraint, not by a missing table.
  def assert_db_rejects(&block)
    assert_equal TABLE, Corvid::PrcBudgetAllowance.table_name
    error = assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
    refute_kind_of PG::UndefinedTable, error.cause
    refute_kind_of PG::UndefinedColumn, error.cause
  end

  def in_savepoint(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  end

  def unscoped_count
    Corvid::PrcBudgetAllowance.unscoped.count
  end

  def db_attributes(id)
    Corvid::PrcBudgetAllowance.unscoped.find(id).attributes
  end

  # -- schema ---------------------------------------------------------------

  test "table is corvid_prc_budget_allowances with the pinned columns" do
    assert_equal TABLE, Corvid::PrcBudgetAllowance.table_name
    expected = %w[
      id tenant_identifier facility_identifier fiscal_year amount_cents currency_iso
      recorded_by_identifier source_note created_at updated_at
    ]
    assert_equal expected.sort, Corvid::PrcBudgetAllowance.column_names.sort
  end

  test "amount_cents column is a non-null bigint" do
    col = Corvid::PrcBudgetAllowance.columns_hash.fetch("amount_cents")
    assert_equal :integer, col.type
    assert_equal 8, col.limit
    assert_equal false, col.null
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PrcBudgetAllowance.first
    end
  end

  # -- valid record ---------------------------------------------------------

  test "a complete allowance is saved in the current tenant" do
    with_tenant(TENANT) do
      allowance = record
      allowance.reload
      assert_equal TENANT, allowance.tenant_identifier
      assert_equal FAC_A, allowance.facility_identifier
      assert_equal FISCAL_YEAR, allowance.fiscal_year
      assert_equal 10_000, allowance.amount_cents
      assert_equal "USD", allowance.currency_iso
      assert_equal STAFF, allowance.recorded_by_identifier
      assert_equal "synthetic allowance note", allowance.source_note
    end
  end

  # -- facility_identifier --------------------------------------------------

  test "facility_identifier may be nil" do
    with_tenant(TENANT) do
      allowance = record(facility_identifier: nil)
      assert_nil allowance.reload.facility_identifier
    end
  end

  test "a blank string facility_identifier is refused" do
    with_tenant(TENANT) do
      [ "", "   " ].each do |blank|
        allowance = build_allowance(facility_identifier: blank)
        refute allowance.save, "facility #{blank.inspect} should be refused"
        assert allowance.errors[:facility_identifier].any?
      end
      assert_equal 0, unscoped_count
    end
  end

  # -- fiscal_year ----------------------------------------------------------

  test "fiscal_year is required" do
    with_tenant(TENANT) do
      allowance = build_allowance(fiscal_year: nil)
      refute allowance.save
      assert allowance.errors[:fiscal_year].any?
      assert_equal 0, unscoped_count
    end
  end

  test "fiscal_year outside 2000..2100 is refused" do
    with_tenant(TENANT) do
      [ 1999, 2101, 0, -2026 ].each do |year|
        allowance = build_allowance(fiscal_year: year)
        refute allowance.save, "fiscal_year #{year} should be refused"
        assert allowance.errors[:fiscal_year].any?
      end
      assert_equal 0, unscoped_count
    end
  end

  test "fiscal_year 2000 and 2100 are accepted" do
    with_tenant(TENANT) do
      assert_equal 2000, record(fiscal_year: 2000).reload.fiscal_year
      assert_equal 2100, record(fiscal_year: 2100).reload.fiscal_year
    end
  end

  # -- amount_cents ---------------------------------------------------------

  test "nil amount_cents is refused" do
    with_tenant(TENANT) do
      allowance = build_allowance(amount_cents: nil)
      refute allowance.valid?
      assert allowance.errors[:amount_cents].any?
      refute allowance.save
      assert_equal 0, unscoped_count
    end
  end

  test "zero and negative amount_cents are refused" do
    with_tenant(TENANT) do
      [ 0, -1, -10_000 ].each do |bad|
        allowance = build_allowance(amount_cents: bad)
        refute allowance.valid?, "#{bad.inspect} should be refused"
        assert allowance.errors[:amount_cents].any?
        refute allowance.save
      end
      assert_equal 0, unscoped_count
    end
  end

  test "non-Integer amount_cents values are validation errors even when whole" do
    with_tenant(TENANT) do
      rejects = [ 100.0, 100.5, BigDecimal("100"), BigDecimal("100.5"), Rational(100, 1), "100", "100.0" ]
      rejects.each do |bad|
        allowance = build_allowance(amount_cents: bad)
        refute allowance.valid?, "#{bad.inspect} (#{bad.class}) should be refused"
        assert allowance.errors[:amount_cents].any?
        saved = nil
        assert_nothing_raised { saved = allowance.save }
        assert_equal false, saved
      end
      assert_equal 0, unscoped_count
    end
  end

  test "amount_cents of 1 and of the bigint maximum are accepted" do
    with_tenant(TENANT) do
      assert_equal 1, record(amount_cents: 1).reload.amount_cents
      assert_equal MAX_CENTS, record(amount_cents: MAX_CENTS).reload.amount_cents
    end
  end

  test "amount_cents above the bigint maximum is a validation error" do
    with_tenant(TENANT) do
      allowance = build_allowance(amount_cents: MAX_CENTS + 1)
      refute allowance.valid?
      assert allowance.errors[:amount_cents].any?
      saved = nil
      assert_nothing_raised { saved = allowance.save }
      assert_equal false, saved
      assert_equal 0, unscoped_count
    end
  end

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      raw_insert(raw_row)
      assert_equal 1, unscoped_count
    end
  end

  test "the database rejects a zero amount_cents" do
    with_tenant(TENANT) do
      assert_db_rejects { raw_insert(raw_row(amount_cents: 0)) }
      assert_equal 0, unscoped_count
    end
  end

  test "the database rejects a negative amount_cents" do
    with_tenant(TENANT) do
      assert_db_rejects { raw_insert(raw_row(amount_cents: -1)) }
      assert_equal 0, unscoped_count
    end
  end

  test "the database rejects a NULL amount_cents" do
    with_tenant(TENANT) do
      assert_db_rejects { raw_insert(raw_row(amount_cents: nil)) }
      assert_equal 0, unscoped_count
    end
  end

  # -- currency_iso ---------------------------------------------------------

  test "currency_iso is required" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        allowance = build_allowance(currency_iso: blank)
        refute allowance.save, "currency #{blank.inspect} should be refused"
        assert allowance.errors[:currency_iso].any?
      end
      assert_equal 0, unscoped_count
    end
  end

  test "a currency_iso unknown to money-rails is refused" do
    with_tenant(TENANT) do
      assert_nil Money::Currency.find("ZZZ"), "ZZZ must be unknown for this test to mean anything"
      [ "ZZZ", "DOLLARS", "US" ].each do |bad|
        allowance = build_allowance(currency_iso: bad)
        refute allowance.save, "currency #{bad.inspect} should be refused"
        assert allowance.errors[:currency_iso].any?
      end
      assert_equal 0, unscoped_count
    end
  end

  test "a known ISO 4217 currency_iso is accepted" do
    with_tenant(TENANT) do
      assert_equal "USD", record(currency_iso: "USD").reload.currency_iso
      assert_equal "CAD", record(currency_iso: "CAD").reload.currency_iso
    end
  end

  # -- recorded_by_identifier and source_note -------------------------------

  test "recorded_by_identifier is required and non-blank" do
    with_tenant(TENANT) do
      [ nil, "", "   " ].each do |blank|
        allowance = build_allowance(recorded_by_identifier: blank)
        refute allowance.save, "recorded_by #{blank.inspect} should be refused"
        assert allowance.errors[:recorded_by_identifier].any?
      end
      assert_equal 0, unscoped_count
    end
  end

  test "source_note is optional" do
    with_tenant(TENANT) do
      assert_nil record(source_note: nil).reload.source_note
    end
  end

  test "source_note longer than 500 characters is refused" do
    with_tenant(TENANT) do
      allowance = build_allowance(source_note: "x" * 501)
      refute allowance.save
      assert allowance.errors[:source_note].any?
      assert_equal 0, unscoped_count
    end
  end

  test "source_note of exactly 500 characters is accepted" do
    with_tenant(TENANT) do
      assert_equal 500, record(source_note: "x" * 500).reload.source_note.length
    end
  end

  # -- append-only: instance writes -----------------------------------------

  INSTANCE_WRITES = {
    "save after a change" => ->(a) { a.amount_cents = 20_000; a.save },
    "save! after a change" => ->(a) { a.amount_cents = 20_000; a.save! },
    "save(validate: false) after a change" => ->(a) { a.amount_cents = 20_000; a.save(validate: false) },
    "update" => ->(a) { a.update(amount_cents: 20_000) },
    "update!" => ->(a) { a.update!(source_note: "changed") },
    "update_attribute" => ->(a) { a.update_attribute(:amount_cents, 20_000) },
    "update_column" => ->(a) { a.update_column(:amount_cents, 20_000) },
    "update_columns" => ->(a) { a.update_columns(amount_cents: 20_000, source_note: "changed") },
    "touch" => ->(a) { a.touch },
    "destroy" => ->(a) { a.destroy },
    "destroy!" => ->(a) { a.destroy! },
    "delete" => ->(a) { a.delete }
  }.freeze

  INSTANCE_WRITES.each do |label, write|
    test "a persisted allowance refuses #{label} and the row is unchanged" do
      with_tenant(TENANT) do
        allowance = record
        snapshot = db_attributes(allowance.id)

        assert_raises(ActiveRecord::ReadOnlyRecord) do
          in_savepoint { write.call(Corvid::PrcBudgetAllowance.find(allowance.id)) }
        end

        assert_equal 1, unscoped_count
        assert_equal snapshot, db_attributes(allowance.id)
      end
    end
  end

  # -- append-only: class and relation writes -------------------------------

  BULK_WRITES = {
    "update_all" => ->(scope, _id, _row) { scope.update_all(amount_cents: 20_000) },
    "delete_all" => ->(scope, _id, _row) { scope.delete_all },
    "destroy_all" => ->(scope, _id, _row) { scope.destroy_all },
    "insert" => ->(scope, _id, row) { scope.insert(row) },
    "insert!" => ->(scope, _id, row) { scope.insert!(row) },
    "insert_all" => ->(scope, _id, row) { scope.insert_all([ row ]) },
    "insert_all!" => ->(scope, _id, row) { scope.insert_all!([ row ]) },
    "upsert" => ->(scope, id, row) { scope.upsert(row.merge(id: id, amount_cents: 20_000)) },
    "upsert_all" => ->(scope, id, row) { scope.upsert_all([ row.merge(id: id, amount_cents: 20_000) ]) },
    "update_counters" => ->(scope, id, _row) { scope.update_counters(id, amount_cents: 1) }
  }.freeze

  BULK_WRITES.each do |label, write|
    test "class-level #{label} raises ReadOnlyRecord and changes nothing" do
      with_tenant(TENANT) do
        allowance = record
        snapshot = db_attributes(allowance.id)

        assert_raises(ActiveRecord::ReadOnlyRecord) do
          in_savepoint { write.call(Corvid::PrcBudgetAllowance, allowance.id, raw_row) }
        end

        assert_equal 1, unscoped_count
        assert_equal snapshot, db_attributes(allowance.id)
      end
    end

    test "relation-level #{label} raises ReadOnlyRecord and changes nothing" do
      with_tenant(TENANT) do
        allowance = record
        snapshot = db_attributes(allowance.id)

        assert_raises(ActiveRecord::ReadOnlyRecord) do
          in_savepoint do
            write.call(Corvid::PrcBudgetAllowance.where(id: allowance.id), allowance.id, raw_row)
          end
        end

        assert_equal 1, unscoped_count
        assert_equal snapshot, db_attributes(allowance.id)
      end
    end
  end

  test "unscoped relation update_all and delete_all are refused too" do
    with_tenant(TENANT) do
      allowance = record
      snapshot = db_attributes(allowance.id)

      assert_raises(ActiveRecord::ReadOnlyRecord) do
        in_savepoint { Corvid::PrcBudgetAllowance.unscoped.update_all(amount_cents: 20_000) }
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        in_savepoint { Corvid::PrcBudgetAllowance.unscoped.delete_all }
      end

      assert_equal snapshot, db_attributes(allowance.id)
    end
  end

  test "creating a record with the id of an existing row fails and leaves that row unchanged" do
    with_tenant(TENANT) do
      allowance = record
      snapshot = db_attributes(allowance.id)

      assert_raises(ActiveRecord::ActiveRecordError) do
        in_savepoint { build_allowance(id: allowance.id, amount_cents: 20_000).save! }
      end
      assert_raises(ActiveRecord::ActiveRecordError) do
        in_savepoint { Corvid::PrcBudgetAllowance.create!(allowance_attrs(id: allowance.id, amount_cents: 30_000)) }
      end

      assert_equal 1, unscoped_count
      assert_equal snapshot, db_attributes(allowance.id)
    end
  end

  test "a correction is a new record and the original is unchanged" do
    with_tenant(TENANT) do
      original = record(amount_cents: 10_000)
      snapshot = db_attributes(original.id)

      correction = record(amount_cents: 12_000, source_note: "corrected figure")

      refute_equal original.id, correction.id
      assert_equal 2, unscoped_count
      assert_equal snapshot, db_attributes(original.id)
    end
  end

  # -- tenant write guard ---------------------------------------------------

  CREATE_PATHS = {
    "save" => ->(attrs) { Corvid::PrcBudgetAllowance.new(attrs).save },
    "save!" => ->(attrs) { Corvid::PrcBudgetAllowance.new(attrs).save! },
    "create" => ->(attrs) { Corvid::PrcBudgetAllowance.create(attrs) },
    "create!" => ->(attrs) { Corvid::PrcBudgetAllowance.create!(attrs) },
    "save(validate: false)" => ->(attrs) { Corvid::PrcBudgetAllowance.new(attrs).save(validate: false) }
  }.freeze

  CREATE_PATHS.each do |label, create|
    test "#{label} with another tenant's identifier raises CrossTenantAccessError and inserts nothing" do
      with_tenant(TENANT) do
        assert_raises(Corvid::CrossTenantAccessError) do
          in_savepoint { create.call(allowance_attrs(tenant_identifier: OTHER_TENANT)) }
        end
      end
      assert_equal 0, unscoped_count
    end

    test "#{label} with no current tenant raises MissingTenantContextError and inserts nothing" do
      assert_nil Corvid::TenantContext.current_tenant_identifier
      assert_raises(Corvid::MissingTenantContextError) do
        in_savepoint { create.call(allowance_attrs(tenant_identifier: TENANT)) }
      end
      assert_equal 0, unscoped_count
    end
  end

  test "the tenant defaults from context when not given" do
    with_tenant(TENANT) do
      assert_equal TENANT, record.reload.tenant_identifier
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's allowances are invisible" do
    other = with_tenant(OTHER_TENANT) { record }

    with_tenant(TENANT) do
      assert_equal 0, Corvid::PrcBudgetAllowance.count
      assert_nil Corvid::PrcBudgetAllowance.find_by(id: other.id)
    end
  end

  # -- strict amount on every path (#1185 amendment) ------------------------

  STRICT_BAD_AMOUNTS = [ 199.99, 199.0, "199", BigDecimal("199"), Rational(199, 1) ].freeze

  # save(validate: false) may return false or raise RecordInvalid; either is a
  # refusal. What matters is that no row is written.
  def refused_unvalidated_save(record)
    in_savepoint { record.save(validate: false) }
  rescue ActiveRecord::RecordInvalid
    false
  end

  STRICT_BAD_AMOUNTS.each do |bad|
    label = "#{bad.inspect} (#{bad.class})"

    test "the reader does not hand out a truncated or rounded amount for #{label}" do
      with_tenant(TENANT) do
        assert_nil build_allowance(amount_cents: bad).amount_cents
      end
    end

    %i[dup clone].each do |copy|
      test "a #{copy} of an unsaved allowance with amount #{label} does not save" do
        with_tenant(TENANT) do
          refute build_allowance(amount_cents: bad).public_send(copy).save
          assert_equal 0, unscoped_count
        end
      end

      test "a #{copy} of an unsaved allowance with amount #{label} does not save under validate: false" do
        with_tenant(TENANT) do
          refute refused_unvalidated_save(build_allowance(amount_cents: bad).public_send(copy))
          assert_equal 0, unscoped_count
        end
      end

      test "a #{copy} of an allowance assigned amount #{label} after build does not save" do
        with_tenant(TENANT) do
          allowance = build_allowance
          allowance.amount_cents = bad
          refute allowance.public_send(copy).save
          assert_equal 0, unscoped_count
        end
      end

      test "a #{copy} of an allowance assigned amount #{label} after build does not save under validate: false" do
        with_tenant(TENANT) do
          allowance = build_allowance
          allowance.amount_cents = bad
          refute refused_unvalidated_save(allowance.public_send(copy))
          assert_equal 0, unscoped_count
        end
      end
    end

    test "new(other.attributes) with amount #{label} does not save" do
      with_tenant(TENANT) do
        attrs = build_allowance(amount_cents: bad).attributes.except("id")
        refute Corvid::PrcBudgetAllowance.new(attrs).save
        assert_equal 0, unscoped_count
      end
    end

    test "new(other.attributes) with amount #{label} does not save under validate: false" do
      with_tenant(TENANT) do
        attrs = build_allowance(amount_cents: bad).attributes.except("id")
        refute refused_unvalidated_save(Corvid::PrcBudgetAllowance.new(attrs))
        assert_equal 0, unscoped_count
      end
    end
  end

  test "an Integer amount still works through dup, reload and where" do
    with_tenant(TENANT) do
      copy = build_allowance(amount_cents: 10_000).dup
      assert copy.save
      saved = copy.reload.amount_cents
      assert_instance_of Integer, saved
      assert_equal 10_000, saved
      assert_equal [ copy.id ], Corvid::PrcBudgetAllowance.where(amount_cents: 10_000).pluck(:id)
    end
  end

  # Validation runs before the read-only check, so a non-Integer update is
  # refused either by returning false or by raising ReadOnlyRecord. What must
  # hold is that it is refused and the stored row is unchanged.
  test "update with a String or Float amount on a persisted allowance is refused and changes nothing" do
    with_tenant(TENANT) do
      allowance = record
      snapshot = db_attributes(allowance.id)

      [ "200", 200.5 ].each do |bad|
        result = begin
          in_savepoint { Corvid::PrcBudgetAllowance.find(allowance.id).update(amount_cents: bad) }
        rescue ActiveRecord::ReadOnlyRecord
          :read_only
        end
        assert_includes [ false, :read_only ], result, "update(amount_cents: #{bad.inspect})"
      end

      assert_equal 1, unscoped_count
      assert_equal snapshot, db_attributes(allowance.id)
    end
  end

  # -- folded from #1069's ledger tests (allowance cases only) --------------

  test "class-level delete, destroy_by, delete_by and touch_all are refused" do
    with_tenant(TENANT) do
      allowance = record
      snapshot = db_attributes(allowance.id)

      [
        -> { Corvid::PrcBudgetAllowance.delete(allowance.id) },
        -> { Corvid::PrcBudgetAllowance.delete_by(id: allowance.id) },
        -> { Corvid::PrcBudgetAllowance.destroy_by(id: allowance.id) },
        -> { Corvid::PrcBudgetAllowance.destroy(allowance.id) },
        -> { Corvid::PrcBudgetAllowance.touch_all },
        -> { Corvid::PrcBudgetAllowance.update(allowance.id, amount_cents: 1) }
      ].each do |write|
        assert_raises(ActiveRecord::ReadOnlyRecord) { in_savepoint { write.call } }
      end

      assert_equal snapshot, db_attributes(allowance.id)
    end
  end

  test "a lower-case currency is refused even though money-rails knows it" do
    with_tenant(TENANT) do
      allowance = build_allowance(amount_cents: 1, currency_iso: "usd")
      refute allowance.valid?
      assert allowance.errors[:currency_iso].any?
    end
  end

  test "save(validate: false) refuses a non-Integer amount and writes nothing" do
    with_tenant(TENANT) do
      before = unscoped_count

      [ 199.99, BigDecimal("100"), "100", 0, -1, nil ].each do |bad|
        refute build_allowance(amount_cents: bad).save(validate: false), "allowance #{bad.inspect}"
      end
      assert_equal before, unscoped_count
    end
  end

  test "save(validate: false) refuses a lower-case or malformed currency and writes nothing" do
    with_tenant(TENANT) do
      before = unscoped_count

      %w[usd Usd US USDX].each do |bad|
        error = assert_raises(ActiveRecord::RecordInvalid, bad) do
          in_savepoint { build_allowance(amount_cents: 100, currency_iso: bad).save!(validate: false) }
        end
        assert error.record.errors[:currency_iso].any?
      end
      assert_equal before, unscoped_count
    end
  end

  SUBCLASS_BULK = {
    "update_all" => ->(scope) { scope.update_all(amount_cents: 99) },
    "delete_all" => ->(scope) { scope.delete_all },
    "insert_all" => ->(scope) { scope.insert_all([ { amount_cents: 1 } ]) }
  }.freeze

  SUBCLASS_BULK.each do |label, write|
    test "a subclass of PrcBudgetAllowance refuses class and relation #{label}" do
      with_tenant(TENANT) do
        existing = record
        snapshot = db_attributes(existing.id)
        subclass = Class.new(Corvid::PrcBudgetAllowance)
        grandchild = Class.new(subclass)

        [ subclass, subclass.where(id: existing.id), subclass.unscoped.where(id: existing.id),
          grandchild.where(id: existing.id) ].each do |scope|
          assert_raises(ActiveRecord::ReadOnlyRecord, "#{label} on #{scope.inspect}") do
            in_savepoint { write.call(scope) }
          end
        end
        assert_equal snapshot, db_attributes(existing.id)
      end
    end
  end

  test "DisableJoinsAssociationRelation is covered when this Rails has it" do
    skip "no DisableJoinsAssociationRelation in this Rails" unless defined?(ActiveRecord::DisableJoinsAssociationRelation)

    [ Corvid::PrcBudgetAllowance, Class.new(Corvid::PrcBudgetAllowance) ].each do |model|
      delegate = model.relation_delegate_class(ActiveRecord::DisableJoinsAssociationRelation)
      assert_includes delegate.ancestors, Corvid::PrcBudgetLedgerEntry::BulkWriteRefusal
    end
  end

  # -- database CHECKs on identifiers (raw insert) --------------------------

  IDENTIFIER_MAX = 255
  DB_BLANKS = [ "\t", "\n", " \t\r\n", "\f\v" ].freeze

  # The statement must be refused by a CHECK constraint specifically.
  def assert_check_violation(&block)
    error = assert_raises(ActiveRecord::StatementInvalid) { in_savepoint(&block) }
    assert_kind_of PG::CheckViolation, error.cause, error.message
  end

  %i[tenant_identifier facility_identifier recorded_by_identifier].each do |field|
    test "the database refuses an allowance #{field} past the maximum" do
      assert_check_violation { raw_insert(raw_row(field => "x" * (IDENTIFIER_MAX + 1))) }
      assert_equal 0, unscoped_count
    end

    DB_BLANKS.each do |blank|
      test "the database refuses an allowance #{field} of #{blank.inspect}" do
        assert_check_violation { raw_insert(raw_row(field => blank)) }
        assert_equal 0, unscoped_count
      end
    end
  end

  test "the database accepts identifiers of exactly the maximum" do
    long = "x" * IDENTIFIER_MAX
    raw_insert(raw_row(facility_identifier: long, recorded_by_identifier: long))
    assert_equal 1, unscoped_count
  end

  test "the database still accepts identifiers with inner whitespace" do
    raw_insert(raw_row(facility_identifier: " fac 609 ", recorded_by_identifier: "\tstaff"))
    assert_equal 1, unscoped_count
  end
end
