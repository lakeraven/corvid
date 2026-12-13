# frozen_string_literal: true

require "test_helper"

module Corvid
  # corvid#609 fix round 2: the reads that decide whether money may be
  # obligated are built from an explicit base, so a caller's ambient relation
  # scope (scoping, unscoped { }, none.scoping) cannot change the answer;
  # strings Postgres cannot store are refused, not raised on; the tenant is a
  # String; and split connection pools fail closed.
  class PrcBudgetLedgerScopeTest < ActiveSupport::TestCase
    TENANT = "tnt_609_scope_a"
    OTHER_TENANT = "tnt_609_scope_b"
    STAFF = "staff_609_1"
    OBLIGATIONS_TABLE = "corvid_prc_budget_obligations"

    def create_allowance!(tenant: TENANT, amount_cents: 10_000, currency_iso: "USD")
      with_tenant(tenant) do
        PrcBudgetAllowance.create!(
          fiscal_year: 2026, amount_cents: amount_cents, currency_iso: currency_iso, recorded_by_identifier: STAFF
        )
      end
    end

    def ledger(tenant = TENANT)
      PrcBudgetLedger.new(tenant: tenant)
    end

    def obligate(allowance, amount_cents:, referral_identifier: "ref_609_scope_7", tenant: TENANT, **overrides)
      ledger(tenant).obligate(
        allowance_id: allowance.id,
        amount_cents: amount_cents,
        currency_iso: "USD",
        referral_identifier: referral_identifier,
        recorded_by_identifier: STAFF,
        **overrides
      )
    end

    def direct_attrs(allowance, **attrs)
      {
        prc_budget_allowance_id: allowance.id,
        referral_identifier: "ref_609_scope_7",
        amount_cents: 9_000,
        currency_iso: "USD",
        recorded_by_identifier: STAFF
      }.merge(attrs)
    end

    def obligated_sum(allowance)
      PrcBudgetObligation.unscoped.where(prc_budget_allowance_id: allowance.id).sum(:amount_cents)
    end

    def in_savepoint(&block)
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end

    # An allowance with 9_000 of its 10_000 already obligated.
    def nearly_spent_allowance!
      allowance = create_allowance!
      assert obligate(allowance, amount_cents: 9_000, referral_identifier: "ref_609_scope_1").obligated?
      allowance
    end

    AMBIENT_SCOPES = {
      "PrcBudgetObligation.where(other referral).scoping" =>
        ->(&blk) { PrcBudgetObligation.unscoped.where(referral_identifier: "ref_609_scope_7").scoping(&blk) },
      "PrcBudgetObligation.where(other referral).scoping(all_queries: true)" =>
        ->(&blk) { PrcBudgetObligation.unscoped.where(referral_identifier: "ref_609_scope_7").scoping(all_queries: true, &blk) },
      "PrcBudgetObligation.none.scoping" => ->(&blk) { PrcBudgetObligation.unscoped.none.scoping(&blk) },
      "PrcBudgetObligation.unscoped { }" => ->(&blk) { PrcBudgetObligation.unscoped(&blk) },
      "PrcBudgetAllowance.none.scoping" => ->(&blk) { PrcBudgetAllowance.unscoped.none.scoping(&blk) },
      "PrcBudgetAllowance.where(id: 0).scoping" => ->(&blk) { PrcBudgetAllowance.unscoped.where(id: 0).scoping(&blk) },
      "PrcBudgetAllowance.unscoped { }" => ->(&blk) { PrcBudgetAllowance.unscoped(&blk) }
    }.freeze

    AMBIENT_SCOPES.each do |label, around|
      test "inside #{label} the ledger still refuses past the remainder and reports it" do
        allowance = nearly_spent_allowance!

        result = around.call { obligate(allowance, amount_cents: 9_000) }
        remaining = around.call { ledger.remaining_cents(allowance.id) }

        assert_equal :insufficient_allowance, result.status, result.reason
        assert_equal 1_000, result.remaining_cents
        assert_equal 1_000, remaining
        assert_equal 9_000, obligated_sum(allowance)
      end

      test "inside #{label} a direct create past the remainder raises and writes nothing" do
        allowance = nearly_spent_allowance!

        error = assert_raises(ActiveRecord::RecordInvalid) do
          in_savepoint { with_tenant(TENANT) { around.call { PrcBudgetObligation.create!(direct_attrs(allowance)) } } }
        end
        assert error.record.errors[:amount_cents].any?, error.message
        assert_equal 9_000, obligated_sum(allowance)
      end

      test "inside #{label} the ledger obligates exactly the remainder" do
        allowance = nearly_spent_allowance!

        result = around.call { obligate(allowance, amount_cents: 1_000) }

        assert_equal :obligated, result.status, result.reason
        assert_equal 0, result.remaining_cents
        assert_equal 10_000, obligated_sum(allowance)
      end
    end

    # -- tenant comes from the service, not the default scope ---------------

    test "inside PrcBudgetAllowance.unscoped { } another tenant's allowance cannot be determined" do
      allowance_a = create_allowance!(tenant: TENANT)

      remaining = PrcBudgetAllowance.unscoped { ledger(OTHER_TENANT).remaining_cents(allowance_a.id) }
      result = PrcBudgetAllowance.unscoped { obligate(allowance_a, amount_cents: 1, tenant: OTHER_TENANT) }

      assert_nil remaining
      assert_equal :could_not_determine, result.status, result.reason
      assert_equal 0, obligated_sum(allowance_a)
    end

    test "inside PrcBudgetAllowance.unscoped { } a direct create against another tenant's allowance is invalid" do
      allowance_a = create_allowance!(tenant: TENANT)

      error = assert_raises(ActiveRecord::RecordInvalid) do
        in_savepoint do
          with_tenant(OTHER_TENANT) { PrcBudgetAllowance.unscoped { PrcBudgetObligation.create!(direct_attrs(allowance_a)) } }
        end
      end
      assert error.record.errors[:prc_budget_allowance].any?, error.message
      assert_equal 0, obligated_sum(allowance_a)
    end

    test "a direct create with validate: false against another tenant's allowance raises RecordInvalid" do
      allowance_a = create_allowance!(tenant: TENANT)

      error = assert_raises(ActiveRecord::RecordInvalid) do
        in_savepoint do
          with_tenant(OTHER_TENANT) do
            PrcBudgetAllowance.unscoped { PrcBudgetObligation.new(direct_attrs(allowance_a)).save!(validate: false) }
          end
        end
      end
      assert error.record.errors[:prc_budget_allowance].any?, error.message
      assert_equal 0, obligated_sum(allowance_a)
    end

    # -- strings Postgres cannot store ----------------------------------------

    UNSTORABLE = {
      "a NUL byte" => "r\u0000x",
      "invalid UTF-8" => (+"r\xFFx").force_encoding(Encoding::UTF_8),
      "binary with a high byte" => (+"r\xFF").force_encoding(Encoding::BINARY),
      "UTF-16" => "ref".encode(Encoding::UTF_16LE)
    }.freeze

    UNSTORABLE.each do |label, bad|
      %i[referral_identifier recorded_by_identifier currency_iso].each do |field|
        test "obligate returns :invalid_request for #{field} with #{label} and leaves the transaction usable" do
          allowance = create_allowance!

          result = ActiveRecord::Base.transaction do
            outcome = obligate(allowance, amount_cents: 1, field => bad)
            # A raised StatementInvalid would have aborted this transaction.
            assert_equal 10_000, ledger.remaining_cents(allowance.id)
            outcome
          end

          assert_equal :invalid_request, result.status
          assert_equal 0, obligated_sum(allowance)
        end
      end

      %i[referral_identifier recorded_by_identifier].each do |field|
        test "an obligation with #{field} of #{label} is invalid, and refused under validate: false" do
          allowance = create_allowance!
          with_tenant(TENANT) do
            record = PrcBudgetObligation.new(direct_attrs(allowance, amount_cents: 1, field => bad))
            refute record.valid?
            assert record.errors[field].any?, record.errors.full_messages.inspect

            error = assert_raises(ActiveRecord::RecordInvalid) do
              in_savepoint { PrcBudgetObligation.new(direct_attrs(allowance, amount_cents: 1, field => bad)).save!(validate: false) }
            end
            assert error.record.errors[field].any?, error.message
          end
          assert_equal 0, obligated_sum(allowance)
        end
      end

      test "an allowance with a facility of #{label} is invalid, and refused under validate: false" do
        with_tenant(TENANT) do
          before = PrcBudgetAllowance.unscoped.count
          attrs = { fiscal_year: 2026, amount_cents: 100, currency_iso: "USD", recorded_by_identifier: STAFF,
                    facility_identifier: bad }
          record = PrcBudgetAllowance.new(attrs)
          refute record.valid?
          assert record.errors[:facility_identifier].any?, record.errors.full_messages.inspect

          assert_raises(ActiveRecord::RecordInvalid) { in_savepoint { PrcBudgetAllowance.new(attrs).save!(validate: false) } }
          assert_equal before, PrcBudgetAllowance.unscoped.count
        end
      end
    end

    # -- the tenant is a String -----------------------------------------------

    test "a non-String tenant is refused with ArgumentError" do
      [ :tnt_609_scope_a, 609, [ TENANT ], "tnt\u0000a" ].each do |bad|
        assert_raises(ArgumentError, bad.inspect) { PrcBudgetLedger.new(tenant: bad) }
      end
    end

    test "a blank tenant is still MissingTenantContextError" do
      [ nil, "", "  " ].each do |blank|
        assert_raises(MissingTenantContextError, blank.inspect) { PrcBudgetLedger.new(tenant: blank) }
      end
    end

    # -- currency Money does not know -----------------------------------------

    test "save(validate: false) refuses a well-formed currency Money does not know" do
      with_tenant(TENANT) do
        before = PrcBudgetAllowance.unscoped.count
        error = assert_raises(ActiveRecord::RecordInvalid) do
          in_savepoint do
            PrcBudgetAllowance.new(
              fiscal_year: 2026, amount_cents: 100, currency_iso: "ZZZ", recorded_by_identifier: STAFF
            ).save!(validate: false)
          end
        end
        assert error.record.errors[:currency_iso].any?
        assert_equal before, PrcBudgetAllowance.unscoped.count
      end
    end

    # -- an already-negative remainder ----------------------------------------

    test "a direct create against an over-obligated allowance says the remainder could not be determined" do
      allowance = create_allowance!(amount_cents: 10_000)
      conn = ActiveRecord::Base.connection
      conn.execute(
        "INSERT INTO #{OBLIGATIONS_TABLE} (tenant_identifier, prc_budget_allowance_id, referral_identifier, " \
        "amount_cents, currency_iso, recorded_by_identifier, created_at, updated_at) VALUES " \
        "(#{conn.quote(TENANT)}, #{Integer(allowance.id)}, 'ref_609_raw', 12000, 'USD', #{conn.quote(STAFF)}, now(), now())"
      )

      error = assert_raises(ActiveRecord::RecordInvalid) do
        in_savepoint { with_tenant(TENANT) { PrcBudgetObligation.create!(direct_attrs(allowance, amount_cents: 1)) } }
      end
      messages = error.record.errors[:amount_cents]
      assert messages.any? { |m| m.include?("could not be determined") }, messages.inspect
      refute messages.any? { |m| m.include?("exceeds") }, messages.inspect
      assert_equal 12_000, obligated_sum(allowance)
    end

    # -- split connection pools fail closed -----------------------------------

    def with_split_pools(&block)
      split = SimpleDelegator.new(PrcBudgetAllowance.connection_pool)
      PrcBudgetAllowance.stub(:connection_pool, split, &block)
    end

    test "the ledger raises SplitConnectionError when the models use different pools" do
      allowance = create_allowance!

      with_split_pools do
        assert_raises(PrcBudgetLedgerEntry::SplitConnectionError) { obligate(allowance, amount_cents: 1) }
        assert_raises(PrcBudgetLedgerEntry::SplitConnectionError) { ledger.remaining_cents(allowance.id) }
      end
      assert_equal 0, obligated_sum(allowance)
    end

    test "a direct create raises SplitConnectionError when the models use different pools" do
      allowance = create_allowance!

      with_split_pools do
        assert_raises(PrcBudgetLedgerEntry::SplitConnectionError) do
          in_savepoint { with_tenant(TENANT) { PrcBudgetObligation.create!(direct_attrs(allowance, amount_cents: 1)) } }
        end
      end
      assert_equal 0, obligated_sum(allowance)
    end

    test "SplitConnectionError is a StandardError" do
      assert_operator PrcBudgetLedgerEntry::SplitConnectionError, :<, StandardError
    end
  end
end
