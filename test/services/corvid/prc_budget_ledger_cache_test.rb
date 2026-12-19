# frozen_string_literal: true

require "test_helper"

module Corvid
  # corvid#609: every read the ledger's decision depends on must reach the
  # database, even with the Active Record query cache on (it is on in every
  # Rails request and job). A cached sum would miss an obligation another
  # connection committed, and a cached isolation level would miss a caller's
  # REPEATABLE READ. Real commits from a second connection, so this class is
  # not transactional and deletes its own rows with raw SQL.
  class PrcBudgetLedgerCacheTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    TENANT = "tnt_609_cache"
    STAFF = "staff_609_1"
    TABLES = %w[corvid_prc_budget_obligations corvid_prc_budget_allowances].freeze

    setup { delete_rows! }
    teardown { delete_rows! }

    def create_allowance!(amount_cents: 10_000)
      with_tenant(TENANT) do
        Corvid::PrcBudgetAllowance.create!(
          fiscal_year: 2026, amount_cents: amount_cents, currency_iso: "USD", recorded_by_identifier: STAFF
        )
      end
    end

    def ledger
      Corvid::PrcBudgetLedger.new(tenant: TENANT)
    end

    def obligate(allowance, amount_cents, referral: "ref_609_cache_main")
      ledger.obligate(
        allowance_id: allowance.id,
        amount_cents: amount_cents,
        currency_iso: "USD",
        referral_identifier: referral,
        recorded_by_identifier: STAFF
      )
    end

    # Commits an obligation on a different connection, as another request would.
    def obligate_elsewhere(allowance, amount_cents)
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          obligate(allowance, amount_cents, referral: "ref_609_cache_other")
        end
      end.value
    end

    def stored_sum(allowance)
      ActiveRecord::Base.connection.uncached do
        ActiveRecord::Base.connection.select_value(
          "SELECT COALESCE(SUM(amount_cents), 0) FROM corvid_prc_budget_obligations " \
          "WHERE prc_budget_allowance_id = #{Integer(allowance.id)}"
        ).to_i
      end
    end

    test "with the query cache on, obligate sees an obligation committed after remaining_cents was read" do
      allowance = create_allowance!(amount_cents: 10_000)

      ActiveRecord::Base.cache do
        assert_equal 10_000, ledger.remaining_cents(allowance.id)
        assert_equal :obligated, obligate_elsewhere(allowance, 8_000).status

        result = obligate(allowance, 8_000)

        assert_equal :insufficient_allowance, result.status
        assert_equal 2_000, result.remaining_cents
      end
      assert_equal 8_000, stored_sum(allowance)
    end

    test "with the query cache on, an earlier refusal does not cache the sum" do
      allowance = create_allowance!(amount_cents: 10_000)

      ActiveRecord::Base.cache do
        assert_equal :insufficient_allowance, obligate(allowance, 10_001).status
        assert_equal :obligated, obligate_elsewhere(allowance, 8_000).status

        assert_equal :insufficient_allowance, obligate(allowance, 8_000).status
      end
      assert_equal 8_000, stored_sum(allowance)
    end

    test "with the query cache on, remaining_cents reflects another connection's commit" do
      allowance = create_allowance!(amount_cents: 10_000)

      ActiveRecord::Base.cache do
        assert_equal 10_000, ledger.remaining_cents(allowance.id)
        assert_equal :obligated, obligate_elsewhere(allowance, 8_000).status

        assert_equal 2_000, ledger.remaining_cents(allowance.id)
      end
    end

    test "with the query cache on, a cached isolation level does not let REPEATABLE READ through" do
      allowance = create_allowance!(amount_cents: 10_000)

      ActiveRecord::Base.cache do
        # A refusal writes nothing, so nothing clears the cache after it.
        assert_equal :insufficient_allowance, obligate(allowance, 10_001).status

        assert_raises(ActiveRecord::TransactionIsolationError) do
          ActiveRecord::Base.transaction(isolation: :repeatable_read) { obligate(allowance, 1) }
        end
      end
      assert_equal 0, stored_sum(allowance)
    end

    test "with the query cache on, a direct create cannot pass the ceiling on a cached sum" do
      allowance = create_allowance!(amount_cents: 10_000)
      attrs = {
        prc_budget_allowance_id: allowance.id, amount_cents: 8_000, currency_iso: "USD",
        referral_identifier: "ref_609_cache_direct", recorded_by_identifier: STAFF
      }

      ActiveRecord::Base.cache do
        with_tenant(TENANT) { assert_equal 0, Corvid::PrcBudgetObligation.sum(:amount_cents) }
        assert_equal :obligated, obligate_elsewhere(allowance, 8_000).status

        with_tenant(TENANT) do
          assert_raises(ActiveRecord::RecordInvalid) { Corvid::PrcBudgetObligation.create!(attrs) }
        end
      end
      assert_equal 8_000, stored_sum(allowance)
    end

    test "a direct create under REPEATABLE READ is refused and inserts nothing" do
      allowance = create_allowance!(amount_cents: 10_000)

      assert_raises(ActiveRecord::TransactionIsolationError) do
        ActiveRecord::Base.transaction(isolation: :repeatable_read) do
          with_tenant(TENANT) do
            Corvid::PrcBudgetObligation.create!(
              prc_budget_allowance_id: allowance.id, amount_cents: 1, currency_iso: "USD",
              referral_identifier: "ref_609_cache_rr", recorded_by_identifier: STAFF
            )
          end
        end
      end
      assert_equal 0, stored_sum(allowance)
    end

    private

    # Raw DELETE: the append-only models refuse delete_all.
    def delete_rows!
      connection = ActiveRecord::Base.connection
      tenant = connection.quote(TENANT)
      TABLES.each { |table| connection.execute("DELETE FROM #{table} WHERE tenant_identifier = #{tenant}") }
    end
  end
end
