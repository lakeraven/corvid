# frozen_string_literal: true

require "test_helper"

# corvid#609: guards that hold on every write path, not only through
# Corvid::PrcBudgetLedger: the allowance ceiling on a direct create, the
# amount and currency rules under save(validate: false), and the bulk-write
# refusals on subclasses.
class Corvid::PrcBudgetLedgerGuardsTest < ActiveSupport::TestCase
  TENANT = "tnt_609_guards"
  STAFF = "staff_609_1"
  OBLIGATIONS_TABLE = "corvid_prc_budget_obligations"

  def create_allowance!(**attrs)
    Corvid::PrcBudgetAllowance.create!(
      { fiscal_year: 2026, amount_cents: 10_000, currency_iso: "USD", recorded_by_identifier: STAFF }.merge(attrs)
    )
  end

  def obligation_attrs(allowance, **attrs)
    {
      prc_budget_allowance_id: allowance.id,
      referral_identifier: "ref_609_guards",
      amount_cents: 9_000,
      currency_iso: "USD",
      recorded_by_identifier: STAFF
    }.merge(attrs)
  end

  def in_savepoint(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  end

  def obligated_sum(allowance)
    Corvid::PrcBudgetObligation.unscoped.where(prc_budget_allowance_id: allowance.id).sum(:amount_cents)
  end

  # -- the allowance ceiling on a direct create -----------------------------

  CEILING_PATHS = {
    "create!" => ->(allowance, attrs) { Corvid::PrcBudgetObligation.create!(attrs) },
    "association create!" => ->(allowance, attrs) {
      allowance.prc_budget_obligations.create!(attrs.except(:prc_budget_allowance_id))
    },
    "save!(validate: false)" => ->(allowance, attrs) { Corvid::PrcBudgetObligation.new(attrs).save!(validate: false) }
  }.freeze

  CEILING_PATHS.each do |label, create|
    test "#{label} past the allowance's remainder raises and writes nothing" do
      with_tenant(TENANT) do
        allowance = create_allowance!(amount_cents: 10_000)
        create.call(allowance, obligation_attrs(allowance))

        error = assert_raises(ActiveRecord::RecordInvalid) do
          in_savepoint { create.call(allowance, obligation_attrs(allowance, referral_identifier: "ref_609_g2")) }
        end
        assert error.record.errors[:amount_cents].any?
        assert_equal 9_000, obligated_sum(allowance)
        assert_equal 1_000, Corvid::PrcBudgetLedger.new(tenant: TENANT).remaining_cents(allowance.id)
      end
    end
  end

  test "create, save and save(validate: false) past the remainder return false and write nothing" do
    with_tenant(TENANT) do
      allowance = create_allowance!(amount_cents: 10_000)
      Corvid::PrcBudgetObligation.create!(obligation_attrs(allowance))

      refute Corvid::PrcBudgetObligation.create(obligation_attrs(allowance)).persisted?
      refute Corvid::PrcBudgetObligation.new(obligation_attrs(allowance)).save
      refute Corvid::PrcBudgetObligation.new(obligation_attrs(allowance)).save(validate: false)
      assert_equal 9_000, obligated_sum(allowance)
    end
  end

  test "a direct create of exactly the remainder is accepted" do
    with_tenant(TENANT) do
      allowance = create_allowance!(amount_cents: 10_000)
      Corvid::PrcBudgetObligation.create!(obligation_attrs(allowance))

      Corvid::PrcBudgetObligation.create!(obligation_attrs(allowance, amount_cents: 1_000))
      assert_equal 10_000, obligated_sum(allowance)
    end
  end

  test "a direct create locks the allowance FOR UPDATE before summing, then inserts" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        statements << payload[:sql] unless payload[:name] == "SCHEMA"
      end
      begin
        Corvid::PrcBudgetObligation.create!(obligation_attrs(allowance))
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      lock_index = statements.index { |sql| sql.include?("corvid_prc_budget_allowances") && sql.match?(/FOR UPDATE/i) }
      sum_index = statements.rindex { |sql| sql.match?(/\A\s*SELECT\b.*SUM/im) && sql.include?(OBLIGATIONS_TABLE) }
      insert_index = statements.index { |sql| sql.match?(/\A\s*INSERT\b/i) && sql.include?(OBLIGATIONS_TABLE) }
      assert lock_index, statements.join("\n")
      assert sum_index, statements.join("\n")
      assert insert_index, statements.join("\n")
      assert_operator lock_index, :<, sum_index
      assert_operator sum_index, :<, insert_index
    end
  end

  test "remaining_cents is nil, not a negative figure, when obligations exceed the allowance" do
    with_tenant(TENANT) do
      allowance = create_allowance!(amount_cents: 10_000)
      # Only raw SQL can get past the model's ceiling; the database has none.
      conn = ActiveRecord::Base.connection
      conn.execute(
        "INSERT INTO #{OBLIGATIONS_TABLE} (tenant_identifier, prc_budget_allowance_id, referral_identifier, " \
        "amount_cents, currency_iso, recorded_by_identifier, created_at, updated_at) VALUES " \
        "(#{conn.quote(TENANT)}, #{Integer(allowance.id)}, 'ref_609_raw', 12000, 'USD', #{conn.quote(STAFF)}, now(), now())"
      )

      assert_nil Corvid::PrcBudgetLedger.new(tenant: TENANT).remaining_cents(allowance.id)
    end
  end

  # -- amount and currency rules under save(validate: false) ----------------

  test "save(validate: false) refuses a non-Integer amount on both models and writes nothing" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      before = Corvid::PrcBudgetAllowance.unscoped.count

      [ 199.99, BigDecimal("100"), "100", 0, -1, nil ].each do |bad|
        refute Corvid::PrcBudgetAllowance.new(
          fiscal_year: 2026, amount_cents: bad, currency_iso: "USD", recorded_by_identifier: STAFF
        ).save(validate: false), "allowance #{bad.inspect}"
        assert_raises(ActiveRecord::RecordInvalid, "obligation #{bad.inspect}") do
          in_savepoint { Corvid::PrcBudgetObligation.new(obligation_attrs(allowance, amount_cents: bad)).save!(validate: false) }
        end
      end
      assert_equal before, Corvid::PrcBudgetAllowance.unscoped.count
      assert_equal 0, obligated_sum(allowance)
    end
  end

  test "save(validate: false) refuses a lower-case or malformed currency and writes nothing" do
    with_tenant(TENANT) do
      before = Corvid::PrcBudgetAllowance.unscoped.count

      %w[usd Usd US USDX].each do |bad|
        error = assert_raises(ActiveRecord::RecordInvalid, bad) do
          in_savepoint do
            Corvid::PrcBudgetAllowance.new(
              fiscal_year: 2026, amount_cents: 100, currency_iso: bad, recorded_by_identifier: STAFF
            ).save!(validate: false)
          end
        end
        assert error.record.errors[:currency_iso].any?
      end
      assert_equal before, Corvid::PrcBudgetAllowance.unscoped.count
    end
  end

  # -- subclasses -----------------------------------------------------------

  BULK = {
    "update_all" => ->(scope) { scope.update_all(amount_cents: 99) },
    "delete_all" => ->(scope) { scope.delete_all },
    "insert_all" => ->(scope) { scope.insert_all([ { amount_cents: 1 } ]) }
  }.freeze

  [ Corvid::PrcBudgetAllowance, Corvid::PrcBudgetObligation ].each do |model|
    BULK.each do |label, write|
      test "a subclass of #{model.name.demodulize} refuses class and relation #{label}" do
        with_tenant(TENANT) do
          allowance = create_allowance!
          Corvid::PrcBudgetObligation.create!(obligation_attrs(allowance, amount_cents: 2_500))
          record = model.unscoped.first
          snapshot = model.unscoped.find(record.id).attributes
          subclass = Class.new(model)
          grandchild = Class.new(subclass)

          [ subclass, subclass.where(id: record.id), subclass.unscoped.where(id: record.id),
            grandchild.where(id: record.id) ].each do |scope|
            assert_raises(ActiveRecord::ReadOnlyRecord, "#{label} on #{scope.inspect}") do
              in_savepoint { write.call(scope) }
            end
          end
          assert_equal snapshot, model.unscoped.find(record.id).attributes
        end
      end
    end
  end

  test "a subclass's association relation refuses bulk writes" do
    with_tenant(TENANT) do
      allowance = create_allowance!
      Corvid::PrcBudgetObligation.create!(obligation_attrs(allowance, amount_cents: 2_500))
      subclass = Class.new(Corvid::PrcBudgetAllowance)
      sub_allowance = subclass.find(allowance.id)

      assert_raises(ActiveRecord::ReadOnlyRecord) { in_savepoint { sub_allowance.prc_budget_obligations.delete_all } }
      assert_raises(ActiveRecord::ReadOnlyRecord) do
        in_savepoint { sub_allowance.prc_budget_obligations.where(amount_cents: 2_500).update_all(amount_cents: 1) }
      end
      assert_equal 2_500, obligated_sum(allowance)
    end
  end

  test "DisableJoinsAssociationRelation is covered when this Rails has it" do
    skip "no DisableJoinsAssociationRelation in this Rails" unless defined?(ActiveRecord::DisableJoinsAssociationRelation)

    [ Corvid::PrcBudgetAllowance, Corvid::PrcBudgetObligation, Class.new(Corvid::PrcBudgetObligation) ].each do |model|
      delegate = model.relation_delegate_class(ActiveRecord::DisableJoinsAssociationRelation)
      assert_includes delegate.ancestors, Corvid::PrcBudgetLedgerEntry::BulkWriteRefusal
    end
  end
end
