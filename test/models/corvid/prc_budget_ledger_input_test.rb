# frozen_string_literal: true

require "test_helper"

module Corvid
  # corvid#609 fix round 3: input the ledger tables cannot hold is refused
  # with an error on every path (the ledger, validations, the create guard
  # under validate: false, the database), never raised from deep inside a
  # cast or an index write:
  # - identifiers longer than 255 characters;
  # - identifiers that are only whitespace of any kind;
  # - ids, fiscal years and identifiers of the wrong Ruby type, which Active
  #   Record would otherwise cast ("3609abc" -> 3609, true -> "t");
  # - a caller-supplied id, and caller-supplied timestamps (overwritten).
  class PrcBudgetLedgerInputTest < ActiveSupport::TestCase
    TENANT = "tnt_609_input"
    STAFF = "staff_609_1"
    MAX = PrcBudgetLedgerEntry::IDENTIFIER_MAX_LENGTH
    ALLOWANCES_TABLE = "corvid_prc_budget_allowances"
    OBLIGATIONS_TABLE = "corvid_prc_budget_obligations"

    def allowance_attrs(**attrs)
      { fiscal_year: 2026, amount_cents: 10_000, currency_iso: "USD", recorded_by_identifier: STAFF }.merge(attrs)
    end

    def create_allowance!(**attrs)
      with_tenant(TENANT) { PrcBudgetAllowance.create!(allowance_attrs(**attrs)) }
    end

    def obligation_attrs(allowance, **attrs)
      {
        prc_budget_allowance_id: allowance.id,
        referral_identifier: "ref_609_input",
        amount_cents: 100,
        currency_iso: "USD",
        recorded_by_identifier: STAFF
      }.merge(attrs)
    end

    def ledger(tenant = TENANT)
      PrcBudgetLedger.new(tenant: tenant)
    end

    def obligate(allowance, tenant: TENANT, **overrides)
      ledger(tenant).obligate(
        allowance_id: allowance.id, amount_cents: 100, currency_iso: "USD",
        referral_identifier: "ref_609_input", recorded_by_identifier: STAFF, **overrides
      )
    end

    def in_savepoint(&block)
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end

    def obligation_count
      PrcBudgetObligation.unscoped.count
    end

    def allowance_count
      PrcBudgetAllowance.unscoped.count
    end

    def raw_insert(table, row)
      conn = ActiveRecord::Base.connection
      now = Time.utc(2026, 1, 1, 12, 0, 0)
      row = row.merge(created_at: now, updated_at: now)
      columns = row.keys.map { |c| conn.quote_column_name(c) }.join(", ")
      values = row.values.map { |v| conn.quote(v) }.join(", ")
      conn.exec_insert("INSERT INTO #{table} (#{columns}) VALUES (#{values})", "raw insert")
    end

    def assert_check_violation(&block)
      error = assert_raises(ActiveRecord::StatementInvalid) { in_savepoint(&block) }
      assert_kind_of PG::CheckViolation, error.cause, error.message
    end

    def raw_allowance_row(**overrides)
      { tenant_identifier: TENANT, fiscal_year: 2026, amount_cents: 100, currency_iso: "USD",
        recorded_by_identifier: STAFF }.merge(overrides)
    end

    def raw_obligation_row(allowance, **overrides)
      { tenant_identifier: TENANT, prc_budget_allowance_id: allowance.id, referral_identifier: "ref_609_raw",
        amount_cents: 100, currency_iso: "USD", recorded_by_identifier: STAFF }.merge(overrides)
    end

    # -- 1. identifier length -------------------------------------------------

    test "obligate with a 2_800-character referral is :invalid_request and leaves the transaction usable" do
      allowance = create_allowance!
      result = ActiveRecord::Base.transaction do
        outcome = obligate(allowance, referral_identifier: "r" * 2_800)
        assert_equal 10_000, ledger.remaining_cents(allowance.id)
        outcome
      end
      assert_equal :invalid_request, result.status
      assert_match(/referral_identifier/, result.reason)
      assert_equal 0, obligation_count
    end

    %i[referral_identifier recorded_by_identifier].each do |field|
      test "obligate refuses a #{field} one character past the maximum and accepts the maximum" do
        allowance = create_allowance!
        assert_equal :invalid_request, obligate(allowance, field => "x" * (MAX + 1)).status
        assert_equal 0, obligation_count
        assert obligate(allowance, field => "x" * MAX).obligated?
      end
    end

    test "obligate with a tenant past the maximum is :invalid_request, and remaining_cents is nil" do
      allowance = create_allowance!
      long = "t" * (MAX + 1)
      result = PrcBudgetLedger.new(tenant: long).obligate(
        allowance_id: allowance.id, amount_cents: 1, currency_iso: "USD",
        referral_identifier: "ref_609_input", recorded_by_identifier: STAFF
      )
      assert_equal :invalid_request, result.status
      assert_nil PrcBudgetLedger.new(tenant: long).remaining_cents(allowance.id)
      assert_equal 0, obligation_count
    end

    test "a 20_000-character facility makes save return false, not raise" do
      with_tenant(TENANT) do
        record = PrcBudgetAllowance.new(allowance_attrs(facility_identifier: "f" * 20_000))
        assert_nothing_raised { refute record.save }
        assert record.errors[:facility_identifier].any?
      end
      assert_equal 0, allowance_count
    end

    %i[facility_identifier recorded_by_identifier].each do |field|
      test "an allowance #{field} past the maximum is invalid and refused under validate: false" do
        with_tenant(TENANT) do
          record = PrcBudgetAllowance.new(allowance_attrs(field => "x" * (MAX + 1)))
          refute record.valid?
          assert record.errors[field].any?
          error = assert_raises(ActiveRecord::RecordInvalid) do
            in_savepoint { PrcBudgetAllowance.new(allowance_attrs(field => "x" * (MAX + 1))).save!(validate: false) }
          end
          assert error.record.errors[field].any?, error.message
          assert PrcBudgetAllowance.create!(allowance_attrs(field => "x" * MAX)).persisted?
        end
      end
    end

    %i[referral_identifier recorded_by_identifier].each do |field|
      test "an obligation #{field} past the maximum is invalid and refused under validate: false" do
        allowance = create_allowance!
        with_tenant(TENANT) do
          record = PrcBudgetObligation.new(obligation_attrs(allowance, field => "x" * (MAX + 1)))
          refute record.valid?
          assert record.errors[field].any?
          error = assert_raises(ActiveRecord::RecordInvalid) do
            in_savepoint do
              PrcBudgetObligation.new(obligation_attrs(allowance, field => "x" * (MAX + 1))).save!(validate: false)
            end
          end
          assert error.record.errors[field].any?, error.message
        end
        assert_equal 0, obligation_count
      end
    end

    test "a tenant_identifier past the maximum is invalid and refused under validate: false" do
      long = "t" * (MAX + 1)
      with_tenant(long) do
        record = PrcBudgetAllowance.new(allowance_attrs)
        refute record.valid?
        assert record.errors[:tenant_identifier].any?
        error = assert_raises(ActiveRecord::RecordInvalid) do
          in_savepoint { PrcBudgetAllowance.new(allowance_attrs).save!(validate: false) }
        end
        assert error.record.errors[:tenant_identifier].any?, error.message
      end
      assert_equal 0, allowance_count
    end

    %i[tenant_identifier facility_identifier recorded_by_identifier].each do |field|
      test "the database refuses an allowance #{field} past the maximum" do
        assert_check_violation { raw_insert(ALLOWANCES_TABLE, raw_allowance_row(field => "x" * (MAX + 1))) }
      end
    end

    %i[referral_identifier recorded_by_identifier].each do |field|
      test "the database refuses an obligation #{field} past the maximum" do
        allowance = create_allowance!
        assert_check_violation { raw_insert(OBLIGATIONS_TABLE, raw_obligation_row(allowance, field => "x" * (MAX + 1))) }
      end
    end

    test "the database accepts identifiers of exactly the maximum" do
      long = "x" * MAX
      raw_insert(ALLOWANCES_TABLE, raw_allowance_row(facility_identifier: long, recorded_by_identifier: long))
      assert_equal 1, allowance_count
    end

    # -- 2. whitespace-only identifiers ---------------------------------------

    WHITESPACE = [ "\t", "\n", " ", " \t\r\n", " ", "　" ].freeze

    WHITESPACE.each do |blank|
      %i[facility_identifier recorded_by_identifier].each do |field|
        test "save(validate: false) refuses an allowance #{field} of #{blank.inspect}" do
          with_tenant(TENANT) do
            error = assert_raises(ActiveRecord::RecordInvalid) do
              in_savepoint { PrcBudgetAllowance.new(allowance_attrs(field => blank)).save!(validate: false) }
            end
            assert error.record.errors[field].any?, error.message
            refute PrcBudgetAllowance.new(allowance_attrs(field => blank)).valid?
          end
          assert_equal 0, allowance_count
        end
      end

      %i[referral_identifier recorded_by_identifier].each do |field|
        test "save(validate: false) refuses an obligation #{field} of #{blank.inspect}" do
          allowance = create_allowance!
          with_tenant(TENANT) do
            error = assert_raises(ActiveRecord::RecordInvalid) do
              in_savepoint { PrcBudgetObligation.new(obligation_attrs(allowance, field => blank)).save!(validate: false) }
            end
            assert error.record.errors[field].any?, error.message
          end
          assert_equal 0, obligation_count
        end
      end
    end

    # The database's [[:space:]] class is ASCII whitespace at least; the
    # model guards above cover the rest of Unicode.
    [ "\t", "\n", " \t\r\n", "\f\v" ].each do |blank|
      %i[tenant_identifier facility_identifier recorded_by_identifier].each do |field|
        test "the database refuses an allowance #{field} of #{blank.inspect}" do
          assert_check_violation { raw_insert(ALLOWANCES_TABLE, raw_allowance_row(field => blank)) }
        end
      end

      %i[tenant_identifier referral_identifier recorded_by_identifier].each do |field|
        test "the database refuses an obligation #{field} of #{blank.inspect}" do
          allowance = create_allowance!
          row = raw_obligation_row(allowance, field => blank)
          # A blank tenant also breaks the foreign key; the CHECK runs first.
          assert_check_violation { raw_insert(OBLIGATIONS_TABLE, row) }
        end
      end
    end

    test "the database still accepts identifiers with inner whitespace" do
      raw_insert(ALLOWANCES_TABLE, raw_allowance_row(facility_identifier: " fac 609 ", recorded_by_identifier: "\tstaff"))
      assert_equal 1, allowance_count
    end

    # -- 3 and 4. types read before cast --------------------------------------

    BAD_ALLOWANCE_IDS = [ "3609abc", 3609.9, 3609.0, "3609", BigDecimal("1"), "\xFF", true ].freeze

    BAD_ALLOWANCE_IDS.each do |bad|
      test "prc_budget_allowance_id #{bad.inspect} is refused on save and under validate: false, never raised" do
        allowance = create_allowance!
        with_tenant(TENANT) do
          record = PrcBudgetObligation.new(obligation_attrs(allowance, prc_budget_allowance_id: bad))
          assert_nothing_raised { refute record.save }
          assert record.errors[:prc_budget_allowance_id].any?, record.errors.full_messages.inspect

          error = assert_raises(ActiveRecord::RecordInvalid) do
            in_savepoint do
              PrcBudgetObligation.new(obligation_attrs(allowance, prc_budget_allowance_id: bad)).save!(validate: false)
            end
          end
          assert error.record.errors[:prc_budget_allowance_id].any?, error.message
        end
        assert_equal 0, obligation_count
      end
    end

    test "the stated reproduction: a direct create with \"3609abc\" does not land on allowance 3609" do
      allowance = create_allowance!
      with_tenant(TENANT) do
        refute PrcBudgetObligation.create(obligation_attrs(allowance, prc_budget_allowance_id: "#{allowance.id}abc")).persisted?
        refute PrcBudgetObligation.create(obligation_attrs(allowance, prc_budget_allowance_id: allowance.id + 0.9)).persisted?
      end
      assert_equal 0, obligation_count
    end

    BAD_FISCAL_YEARS = [ "2026.9", 2026.9, 2026.0, "2026", BigDecimal("2026"), "\xFF", true ].freeze

    BAD_FISCAL_YEARS.each do |bad|
      test "fiscal_year #{bad.inspect} is refused by valid? and under validate: false, never raised" do
        with_tenant(TENANT) do
          record = PrcBudgetAllowance.new(allowance_attrs(fiscal_year: bad))
          assert_nothing_raised { refute record.valid? }
          assert record.errors[:fiscal_year].any?, record.errors.full_messages.inspect

          error = assert_raises(ActiveRecord::RecordInvalid) do
            in_savepoint { PrcBudgetAllowance.new(allowance_attrs(fiscal_year: bad)).save!(validate: false) }
          end
          assert error.record.errors[:fiscal_year].any?, error.message
        end
        assert_equal 0, allowance_count
      end
    end

    NON_STRINGS = [ true, false, :staff_609, 609, 6.09, [ "staff" ] ].freeze

    NON_STRINGS.each do |bad|
      %i[facility_identifier recorded_by_identifier].each do |field|
        test "an allowance #{field} of #{bad.inspect} is refused, not cast to text" do
          with_tenant(TENANT) do
            record = PrcBudgetAllowance.new(allowance_attrs(field => bad))
            refute record.valid?
            assert record.errors[field].any?, record.errors.full_messages.inspect
            error = assert_raises(ActiveRecord::RecordInvalid) do
              in_savepoint { PrcBudgetAllowance.new(allowance_attrs(field => bad)).save!(validate: false) }
            end
            assert error.record.errors[field].any?, error.message
          end
          assert_equal 0, allowance_count
        end
      end

      %i[referral_identifier recorded_by_identifier].each do |field|
        test "an obligation #{field} of #{bad.inspect} is refused, not cast to text" do
          allowance = create_allowance!
          with_tenant(TENANT) do
            record = PrcBudgetObligation.new(obligation_attrs(allowance, field => bad))
            refute record.valid?
            assert record.errors[field].any?, record.errors.full_messages.inspect
            error = assert_raises(ActiveRecord::RecordInvalid) do
              in_savepoint { PrcBudgetObligation.new(obligation_attrs(allowance, field => bad)).save!(validate: false) }
            end
            assert error.record.errors[field].any?, error.message
          end
          assert_equal 0, obligation_count
        end
      end
    end

    test "a non-String tenant_identifier is refused, not cast to text" do
      with_tenant(TENANT) do
        record = PrcBudgetAllowance.new(allowance_attrs(tenant_identifier: :tnt_609_input))
        refute record.valid?
        assert record.errors[:tenant_identifier].any?, record.errors.full_messages.inspect
        error = assert_raises(ActiveRecord::RecordInvalid) do
          in_savepoint { PrcBudgetAllowance.new(allowance_attrs(tenant_identifier: :tnt_609_input)).save!(validate: false) }
        end
        assert error.record.errors[:tenant_identifier].any?, error.message
      end
      assert_equal 0, allowance_count
    end

    test "an association-built obligation still carries an Integer allowance id" do
      allowance = create_allowance!
      with_tenant(TENANT) do
        assert allowance.prc_budget_obligations.create!(obligation_attrs(allowance).except(:prc_budget_allowance_id)).persisted?
        assert PrcBudgetObligation.create!(obligation_attrs(allowance).except(:prc_budget_allowance_id)
                                                                     .merge(prc_budget_allowance: allowance)).persisted?
      end
    end

    # -- 5. caller-supplied id and timestamps ---------------------------------

    test "a caller-supplied id is refused on both models, under validate: false too" do
      allowance = create_allowance!
      free_id = allowance.id + 1_000_000
      with_tenant(TENANT) do
        refute PrcBudgetAllowance.new(allowance_attrs(id: free_id)).save
        error = assert_raises(ActiveRecord::RecordInvalid) do
          in_savepoint { PrcBudgetAllowance.new(allowance_attrs(id: free_id)).save!(validate: false) }
        end
        assert error.record.errors[:id].any?, error.message

        refute PrcBudgetObligation.new(obligation_attrs(allowance, id: free_id)).save
        error = assert_raises(ActiveRecord::RecordInvalid) do
          in_savepoint { PrcBudgetObligation.new(obligation_attrs(allowance, id: free_id)).save!(validate: false) }
        end
        assert error.record.errors[:id].any?, error.message
      end
      assert_equal 1, allowance_count
      assert_equal 0, obligation_count
    end

    test "caller-supplied timestamps are replaced with the time of the create" do
      backdated = Time.utc(2001, 1, 1)
      started = Time.current
      allowance = create_allowance!(created_at: backdated, updated_at: backdated)
      obligation = with_tenant(TENANT) do
        PrcBudgetObligation.new(obligation_attrs(allowance, created_at: backdated, updated_at: backdated))
                           .tap { |o| o.save!(validate: false) }
      end

      [ allowance, obligation ].each do |row|
        stored = row.class.unscoped.where(id: row.id).pick(:created_at, :updated_at)
        stored.each { |time| assert_operator time, :>=, started - 1, "#{row.class.name} kept a backdated timestamp" }
      end
    end
  end
end
