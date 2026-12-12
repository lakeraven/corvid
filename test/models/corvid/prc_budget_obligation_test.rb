# frozen_string_literal: true

require "test_helper"

# corvid#609 (slice 1): an obligation (encumbrance) against a Corvid-owned PRC
# budget allowance. Append-only, integer cents, same tenant and currency as
# the allowance it draws on.
class Corvid::PrcBudgetObligationTest < ActiveSupport::TestCase
  TENANT = "tnt_609"
  OTHER_TENANT = "tnt_609_other"
  FAC_A = "fac_609_a"
  STAFF = "staff_609_1"
  REFERRAL = "ref_609_1"
  MAX_CENTS = 9_223_372_036_854_775_807
  TABLE = "corvid_prc_budget_obligations"
  ALLOWANCE_TABLE = "corvid_prc_budget_allowances"

  def create_allowance!(**attrs)
    Corvid::PrcBudgetAllowance.create!(
      {
        facility_identifier: FAC_A,
        fiscal_year: 2026,
        amount_cents: 10_000,
        currency_iso: "USD",
        recorded_by_identifier: STAFF,
        source_note: "synthetic allowance note"
      }.merge(attrs)
    )
  end

  def obligation_attrs(allowance, **attrs)
    {
      prc_budget_allowance_id: allowance&.id,
      referral_identifier: REFERRAL,
      amount_cents: 2_500,
      currency_iso: "USD",
      recorded_by_identifier: STAFF
    }.merge(attrs)
  end

  def build_obligation(allowance, **attrs)
    Corvid::PrcBudgetObligation.new(obligation_attrs(allowance, **attrs))
  end

  def record(allowance, **attrs)
    build_obligation(allowance, **attrs).tap(&:save!)
  end

  def raw_row(allowance_id, overrides = {})
    now = Time.utc(2026, 1, 1, 12, 0, 0)
    {
      tenant_identifier: TENANT,
      prc_budget_allowance_id: allowance_id,
      referral_identifier: REFERRAL,
      amount_cents: 2_500,
      currency_iso: "USD",
      recorded_by_identifier: STAFF,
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
    assert_equal TABLE, Corvid::PrcBudgetObligation.table_name
    error = assert_raises(ActiveRecord::StatementInvalid) do
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end
    refute_kind_of PG::UndefinedTable, error.cause
    refute_kind_of PG::UndefinedColumn, error.cause
  end

  def in_savepoint(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  end

  def refused?
    result = in_savepoint { yield }
    result == false
  rescue ActiveRecord::ActiveRecordError, ActiveModel::ValidationError, Corvid::CrossTenantAccessError
    true
  end

  def unscoped_count
    Corvid::PrcBudgetObligation.unscoped.count
  end

  def db_attributes(id)
    Corvid::PrcBudgetObligation.unscoped.find(id).attributes
  end

  # -- schema ---------------------------------------------------------------

  test "table is corvid_prc_budget_obligations with the pinned columns" do
    assert_equal TABLE, Corvid::PrcBudgetObligation.table_name
    expected = %w[
      id tenant_identifier prc_budget_allowance_id referral_identifier amount_cents
      currency_iso recorded_by_identifier created_at updated_at
    ]
    assert_equal expected.sort, Corvid::PrcBudgetObligation.column_names.sort
  end

  test "amount_cents column is a non-null bigint" do
    col = Corvid::PrcBudgetObligation.columns_hash.fetch("amount_cents")
    assert_equal :integer, col.type
    assert_equal 8, col.limit
    assert_equal false, col.null
  end

  test "queries without tenant context raise" do
    assert_raises(Corvid::MissingTenantContextError) do
      Corvid::PrcBudgetObligation.first
    end
  end

  test "belongs to prc_budget_allowance" do
    reflection = Corvid::PrcBudgetObligation.reflect_on_association(:prc_budget_allowance)
    assert reflection, "expected belongs_to :prc_budget_allowance"
    assert_equal :belongs_to, reflection.macro
    assert_equal "Corvid::PrcBudgetAllowance", reflection.klass.name
  end

  test "the existing RPMS-mirror PrcObligation keeps its own table" do
    assert_equal "corvid_prc_obligations", Corvid::PrcObligation.table_name
    refute_equal Corvid::PrcObligation.table_name, Corvid::PrcBudgetObligation.table_name
  end

  # -- valid record ---------------------------------------------------------

  test "a complete obligation is saved against its allowance in the current tenant" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      obligation = record(allowance)
      obligation.reload
      assert_equal TENANT, obligation.tenant_identifier
      assert_equal allowance.id, obligation.prc_budget_allowance_id
      assert_equal allowance, obligation.prc_budget_allowance
      assert_equal REFERRAL, obligation.referral_identifier
      assert_equal 2_500, obligation.amount_cents
      assert_equal "USD", obligation.currency_iso
      assert_equal STAFF, obligation.recorded_by_identifier
      assert_equal [ obligation ], allowance.prc_budget_obligations.to_a
    end
  end

  # -- prc_budget_allowance -------------------------------------------------

  test "prc_budget_allowance_id is required" do
    with_tenant(TENANT) do
      obligation = build_obligation(nil)
      refute obligation.save
      assert obligation.errors[:prc_budget_allowance].any? || obligation.errors[:prc_budget_allowance_id].any?
      assert_equal 0, unscoped_count
    end
  end

  test "an unknown prc_budget_allowance_id is refused" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      obligation = build_obligation(allowance, prc_budget_allowance_id: allowance.id + 100_000)
      assert refused? { obligation.save }
      assert_equal 0, unscoped_count
    end
  end

  test "the database rejects a NULL prc_budget_allowance_id" do
    with_tenant(TENANT) do
      assert_db_rejects { raw_insert(raw_row(nil)) }
      assert_equal 0, unscoped_count
    end
  end

  test "the database rejects an obligation row naming no existing allowance" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      assert_db_rejects { raw_insert(raw_row(allowance.id + 100_000)) }
      assert_equal 0, unscoped_count
    end
  end

  # -- referral_identifier and recorded_by_identifier -----------------------

  test "referral_identifier is required and non-blank" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      [ nil, "", "   " ].each do |blank|
        obligation = build_obligation(allowance, referral_identifier: blank)
        refute obligation.save, "referral #{blank.inspect} should be refused"
        assert obligation.errors[:referral_identifier].any?
      end
      assert_equal 0, unscoped_count
    end
  end

  test "recorded_by_identifier is required and non-blank" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      [ nil, "", "   " ].each do |blank|
        obligation = build_obligation(allowance, recorded_by_identifier: blank)
        refute obligation.save, "recorded_by #{blank.inspect} should be refused"
        assert obligation.errors[:recorded_by_identifier].any?
      end
      assert_equal 0, unscoped_count
    end
  end

  # -- amount_cents ---------------------------------------------------------

  test "nil amount_cents is refused" do
    with_tenant(TENANT) do
      obligation = build_obligation(create_allowance!, amount_cents: nil)
      refute obligation.valid?
      assert obligation.errors[:amount_cents].any?
      refute obligation.save
      assert_equal 0, unscoped_count
    end
  end

  test "zero and negative amount_cents are refused" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      [ 0, -1, -2_500 ].each do |bad|
        obligation = build_obligation(allowance, amount_cents: bad)
        refute obligation.valid?, "#{bad.inspect} should be refused"
        assert obligation.errors[:amount_cents].any?
        refute obligation.save
      end
      assert_equal 0, unscoped_count
    end
  end

  test "non-Integer amount_cents values are validation errors even when whole" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      rejects = [ 100.0, 100.5, BigDecimal("100"), BigDecimal("100.5"), Rational(100, 1), "100", "100.0" ]
      rejects.each do |bad|
        obligation = build_obligation(allowance, amount_cents: bad)
        refute obligation.valid?, "#{bad.inspect} (#{bad.class}) should be refused"
        assert obligation.errors[:amount_cents].any?
        saved = nil
        assert_nothing_raised { saved = obligation.save }
        assert_equal false, saved
      end
      assert_equal 0, unscoped_count
    end
  end

  test "amount_cents of 1 is accepted" do
    with_tenant(TENANT) do
      assert_equal 1, record(create_allowance!, amount_cents: 1).reload.amount_cents
    end
  end

  test "amount_cents of the bigint maximum is accepted by the model" do
    with_tenant(TENANT) do
      allowance = create_allowance!(amount_cents: MAX_CENTS)
      assert_equal MAX_CENTS, record(allowance, amount_cents: MAX_CENTS).reload.amount_cents
    end
  end

  test "amount_cents above the bigint maximum is a validation error" do
    with_tenant(TENANT) do
      obligation = build_obligation(create_allowance!, amount_cents: MAX_CENTS + 1)
      refute obligation.valid?
      assert obligation.errors[:amount_cents].any?
      saved = nil
      assert_nothing_raised { saved = obligation.save }
      assert_equal false, saved
      assert_equal 0, unscoped_count
    end
  end

  test "the database accepts a valid raw row so constraint tests are not vacuous" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      raw_insert(raw_row(allowance.id))
      assert_equal 1, unscoped_count
    end
  end

  test "the database rejects a zero amount_cents" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      assert_db_rejects { raw_insert(raw_row(allowance.id, amount_cents: 0)) }
      assert_equal 0, unscoped_count
    end
  end

  test "the database rejects a negative amount_cents" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      assert_db_rejects { raw_insert(raw_row(allowance.id, amount_cents: -1)) }
      assert_equal 0, unscoped_count
    end
  end

  test "the database rejects a NULL amount_cents" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      assert_db_rejects { raw_insert(raw_row(allowance.id, amount_cents: nil)) }
      assert_equal 0, unscoped_count
    end
  end

  # -- currency_iso ---------------------------------------------------------

  test "currency_iso is required" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      [ nil, "", "   " ].each do |blank|
        obligation = build_obligation(allowance, currency_iso: blank)
        refute obligation.save, "currency #{blank.inspect} should be refused"
        assert obligation.errors[:currency_iso].any?
      end
      assert_equal 0, unscoped_count
    end
  end

  test "a currency_iso different from the allowance's is refused" do
    with_tenant(TENANT) do
      allowance = create_allowance!(currency_iso: "USD")
      obligation = build_obligation(allowance, currency_iso: "CAD")
      refute obligation.save
      assert obligation.errors[:currency_iso].any?
      assert_equal 0, unscoped_count
    end
  end

  test "a currency_iso equal to a non-USD allowance's is accepted" do
    with_tenant(TENANT) do
      allowance = create_allowance!(currency_iso: "CAD")
      assert_equal "CAD", record(allowance, currency_iso: "CAD").reload.currency_iso
    end
  end

  test "the database rejects a row whose currency_iso differs from its allowance's" do
    with_tenant(TENANT) do
      allowance = create_allowance!(currency_iso: "USD")
      assert_db_rejects { raw_insert(raw_row(allowance.id, currency_iso: "CAD")) }
      assert_equal 0, unscoped_count
    end
  end

  # -- append-only: instance writes -----------------------------------------

  INSTANCE_WRITES = {
    "save after a change" => ->(o) { o.amount_cents = 9_000; o.save },
    "save! after a change" => ->(o) { o.amount_cents = 9_000; o.save! },
    "save(validate: false) after a change" => ->(o) { o.amount_cents = 9_000; o.save(validate: false) },
    "update" => ->(o) { o.update(amount_cents: 9_000) },
    "update!" => ->(o) { o.update!(referral_identifier: "ref_609_changed") },
    "update_attribute" => ->(o) { o.update_attribute(:amount_cents, 9_000) },
    "update_column" => ->(o) { o.update_column(:amount_cents, 9_000) },
    "update_columns" => ->(o) { o.update_columns(amount_cents: 9_000, referral_identifier: "ref_609_changed") },
    "touch" => ->(o) { o.touch },
    "destroy" => ->(o) { o.destroy },
    "destroy!" => ->(o) { o.destroy! },
    "delete" => ->(o) { o.delete }
  }.freeze

  INSTANCE_WRITES.each do |label, write|
    test "a persisted obligation refuses #{label} and the row is unchanged" do
      with_tenant(TENANT) do
        obligation = record(create_allowance!)
        snapshot = db_attributes(obligation.id)

        assert_raises(ActiveRecord::ReadOnlyRecord) do
          in_savepoint { write.call(Corvid::PrcBudgetObligation.find(obligation.id)) }
        end

        assert_equal 1, unscoped_count
        assert_equal snapshot, db_attributes(obligation.id)
      end
    end
  end

  # -- append-only: class and relation writes -------------------------------

  BULK_WRITES = {
    "update_all" => ->(scope, _id, _row) { scope.update_all(amount_cents: 9_000) },
    "delete_all" => ->(scope, _id, _row) { scope.delete_all },
    "destroy_all" => ->(scope, _id, _row) { scope.destroy_all },
    "insert" => ->(scope, _id, row) { scope.insert(row) },
    "insert!" => ->(scope, _id, row) { scope.insert!(row) },
    "insert_all" => ->(scope, _id, row) { scope.insert_all([ row ]) },
    "insert_all!" => ->(scope, _id, row) { scope.insert_all!([ row ]) },
    "upsert" => ->(scope, id, row) { scope.upsert(row.merge(id: id, amount_cents: 9_000)) },
    "upsert_all" => ->(scope, id, row) { scope.upsert_all([ row.merge(id: id, amount_cents: 9_000) ]) },
    "update_counters" => ->(scope, id, _row) { scope.update_counters(id, amount_cents: 1) }
  }.freeze

  BULK_WRITES.each do |label, write|
    test "class-level #{label} raises ReadOnlyRecord and changes nothing" do
      with_tenant(TENANT) do
        allowance = create_allowance!
        obligation = record(allowance)
        snapshot = db_attributes(obligation.id)

        assert_raises(ActiveRecord::ReadOnlyRecord) do
          in_savepoint { write.call(Corvid::PrcBudgetObligation, obligation.id, raw_row(allowance.id)) }
        end

        assert_equal 1, unscoped_count
        assert_equal snapshot, db_attributes(obligation.id)
      end
    end

    test "relation-level #{label} raises ReadOnlyRecord and changes nothing" do
      with_tenant(TENANT) do
        allowance = create_allowance!
        obligation = record(allowance)
        snapshot = db_attributes(obligation.id)

        assert_raises(ActiveRecord::ReadOnlyRecord) do
          in_savepoint do
            write.call(
              Corvid::PrcBudgetObligation.where(id: obligation.id), obligation.id, raw_row(allowance.id)
            )
          end
        end

        assert_equal 1, unscoped_count
        assert_equal snapshot, db_attributes(obligation.id)
      end
    end
  end

  test "writes through the allowance's association are refused too" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      obligation = record(allowance)
      snapshot = db_attributes(obligation.id)

      assert_raises(ActiveRecord::ReadOnlyRecord) do
        in_savepoint { allowance.prc_budget_obligations.update_all(amount_cents: 9_000) }
      end
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        in_savepoint { allowance.prc_budget_obligations.delete_all }
      end

      assert_equal 1, unscoped_count
      assert_equal snapshot, db_attributes(obligation.id)
    end
  end

  test "creating a record with the id of an existing row fails and leaves that row unchanged" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      obligation = record(allowance)
      snapshot = db_attributes(obligation.id)

      assert_raises(ActiveRecord::ActiveRecordError) do
        in_savepoint { build_obligation(allowance, id: obligation.id, amount_cents: 9_000).save! }
      end
      assert_raises(ActiveRecord::ActiveRecordError) do
        in_savepoint do
          Corvid::PrcBudgetObligation.create!(obligation_attrs(allowance, id: obligation.id, amount_cents: 8_000))
        end
      end

      assert_equal 1, unscoped_count
      assert_equal snapshot, db_attributes(obligation.id)
    end
  end

  # -- tenant write guard ---------------------------------------------------

  CREATE_PATHS = {
    "save" => ->(attrs) { Corvid::PrcBudgetObligation.new(attrs).save },
    "save!" => ->(attrs) { Corvid::PrcBudgetObligation.new(attrs).save! },
    "create" => ->(attrs) { Corvid::PrcBudgetObligation.create(attrs) },
    "create!" => ->(attrs) { Corvid::PrcBudgetObligation.create!(attrs) },
    "save(validate: false)" => ->(attrs) { Corvid::PrcBudgetObligation.new(attrs).save(validate: false) }
  }.freeze

  CREATE_PATHS.each do |label, create|
    test "#{label} with another tenant's identifier raises CrossTenantAccessError and inserts nothing" do
      with_tenant(TENANT) do
        allowance = create_allowance!
        assert_raises(Corvid::CrossTenantAccessError) do
          in_savepoint { create.call(obligation_attrs(allowance, tenant_identifier: OTHER_TENANT)) }
        end
      end
      assert_equal 0, unscoped_count
    end

    test "#{label} with no current tenant raises MissingTenantContextError and inserts nothing" do
      allowance = with_tenant(TENANT) { create_allowance! }
      attrs = obligation_attrs(allowance, tenant_identifier: TENANT)

      assert_nil Corvid::TenantContext.current_tenant_identifier
      assert_raises(Corvid::MissingTenantContextError) do
        in_savepoint { create.call(attrs) }
      end
      assert_equal 0, unscoped_count
    end

    test "#{label} against another tenant's allowance is refused and inserts nothing" do
      foreign = with_tenant(OTHER_TENANT) { create_allowance! }

      with_tenant(TENANT) do
        attrs = obligation_attrs(foreign, tenant_identifier: TENANT)
        assert refused? { create.call(attrs).then { |r| r.respond_to?(:persisted?) ? r.persisted? : r } },
          "#{label} must not attach an obligation to another tenant's allowance"
      end
      assert_equal 0, unscoped_count
    end
  end

  test "an obligation built with another tenant's allowance object is not valid" do
    foreign = with_tenant(OTHER_TENANT) { create_allowance! }

    with_tenant(TENANT) do
      obligation = Corvid::PrcBudgetObligation.new(
        obligation_attrs(nil).except(:prc_budget_allowance_id).merge(prc_budget_allowance: foreign)
      )
      assert_equal TENANT, obligation.tap(&:valid?).tenant_identifier
      refute obligation.valid?
      assert refused? { obligation.save }
    end
    assert_equal 0, unscoped_count
  end

  test "the database rejects a row whose tenant differs from its allowance's tenant" do
    foreign = with_tenant(OTHER_TENANT) { create_allowance! }

    with_tenant(TENANT) do
      assert_db_rejects { raw_insert(raw_row(foreign.id, tenant_identifier: TENANT)) }
    end
    assert_equal 0, unscoped_count
  end

  test "the tenant defaults from context when not given" do
    with_tenant(TENANT) do
      assert_equal TENANT, record(create_allowance!).reload.tenant_identifier
    end
  end

  # -- tenant isolation -----------------------------------------------------

  test "another tenant's obligations are invisible" do
    other = with_tenant(OTHER_TENANT) { record(create_allowance!) }

    with_tenant(TENANT) do
      assert_equal 0, Corvid::PrcBudgetObligation.count
      assert_nil Corvid::PrcBudgetObligation.find_by(id: other.id)
    end
  end
end
