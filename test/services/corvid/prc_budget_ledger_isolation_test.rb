# frozen_string_literal: true

require "test_helper"

module Corvid
  # corvid#609: the allowance lock only protects the remainder when each
  # statement takes a fresh snapshot. Under REPEATABLE READ a waiting
  # obligation would sum a snapshot from before the one it waited on, so the
  # ledger refuses that level. Not transactional: Postgres fixes isolation at
  # a transaction's first statement, so the test opens its own.
  class PrcBudgetLedgerIsolationTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    TENANT = "tnt_609_isolation"
    STAFF = "staff_609_1"
    TABLES = %w[corvid_prc_budget_obligations corvid_prc_budget_allowances].freeze

    setup { delete_rows! }
    teardown { delete_rows! }

    test "obligate refuses to run under REPEATABLE READ and inserts nothing" do
      allowance = with_tenant(TENANT) do
        Corvid::PrcBudgetAllowance.create!(
          fiscal_year: 2026, amount_cents: 10_000, currency_iso: "USD", recorded_by_identifier: STAFF
        )
      end
      ledger = Corvid::PrcBudgetLedger.new(tenant: TENANT)

      assert_raises(ActiveRecord::TransactionIsolationError) do
        ActiveRecord::Base.transaction(isolation: :repeatable_read) do
          ledger.obligate(
            allowance_id: allowance.id,
            amount_cents: 1,
            currency_iso: "USD",
            referral_identifier: "ref_609_isolation",
            recorded_by_identifier: STAFF
          )
        end
      end

      assert_equal 0, ActiveRecord::Base.connection.select_value(
        "SELECT COUNT(*) FROM corvid_prc_budget_obligations WHERE prc_budget_allowance_id = #{Integer(allowance.id)}"
      ).to_i
      assert_equal 10_000, ledger.remaining_cents(allowance.id)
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
