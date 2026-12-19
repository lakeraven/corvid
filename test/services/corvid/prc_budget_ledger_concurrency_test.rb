# frozen_string_literal: true

require "test_helper"

module Corvid
  # corvid#609 (slice 1): concurrent obligations against one allowance must
  # never over-obligate it. Real connections and real commits, so this class
  # is not transactional and deletes its own rows with raw SQL (the models
  # refuse delete_all).
  class PrcBudgetLedgerConcurrencyTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    TENANT = "tnt_609_concurrency"
    FACILITY = "fac_609_a"
    STAFF = "staff_609_1"
    EACH_CENTS = 3_000
    ALLOWANCES_TABLE = "corvid_prc_budget_allowances"
    OBLIGATIONS_TABLE = "corvid_prc_budget_obligations"

    setup { delete_ledger_rows! }
    teardown { delete_ledger_rows! }

    test "concurrent obligations never exceed the allowance" do
      thread_count = [ [ 6, ActiveRecord::Base.connection_pool.size - 1 ].min, 2 ].max
      allowance_cents = thread_count >= 4 ? 10_000 : 5_000
      expected_obligated = allowance_cents / EACH_CENTS
      expected_refused = thread_count - expected_obligated
      assert_operator expected_refused, :>=, 1, "the test needs at least one obligation to be refused"

      allowance = with_tenant(TENANT) do
        Corvid::PrcBudgetAllowance.create!(
          facility_identifier: FACILITY,
          fiscal_year: 2026,
          amount_cents: allowance_cents,
          currency_iso: "USD",
          recorded_by_identifier: STAFF,
          source_note: "synthetic concurrency allowance"
        )
      end
      # Hand the main thread's connection back so every worker can check one out.
      ActiveRecord::Base.release_connection

      ready = Queue.new
      start = Queue.new

      threads = Array.new(thread_count) do |index|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            connection.execute("SET lock_timeout = '20s'")
            begin
              ledger = Corvid::PrcBudgetLedger.new(tenant: TENANT)
              ready << index
              start.pop
              ledger.obligate(
                allowance_id: allowance.id,
                amount_cents: EACH_CENTS,
                currency_iso: "USD",
                referral_identifier: "ref_609_#{index + 1}",
                recorded_by_identifier: STAFF
              )
            ensure
              connection.execute("RESET lock_timeout")
            end
          end
        end
      end

      begin
        Timeout.timeout(30) { thread_count.times { ready.pop } }
      ensure
        thread_count.times { start << :go }
      end

      results = threads.map do |thread|
        assert thread.join(60), "an obligating thread did not finish"
        thread.value
      end

      statuses = results.map(&:status)
      assert_equal expected_obligated, statuses.count(:obligated), statuses.inspect
      assert_equal expected_refused, statuses.count(:insufficient_allowance), statuses.inspect

      sum = ActiveRecord::Base.connection.select_value(
        "SELECT COALESCE(SUM(amount_cents), 0) FROM #{OBLIGATIONS_TABLE} " \
        "WHERE prc_budget_allowance_id = #{Integer(allowance.id)}"
      ).to_i
      rows = ActiveRecord::Base.connection.select_value(
        "SELECT COUNT(*) FROM #{OBLIGATIONS_TABLE} WHERE prc_budget_allowance_id = #{Integer(allowance.id)}"
      ).to_i

      assert_equal expected_obligated * EACH_CENTS, sum
      assert_operator sum, :<=, allowance_cents
      assert_equal expected_obligated, rows
      assert_equal allowance_cents - sum, Corvid::PrcBudgetLedger.new(tenant: TENANT).remaining_cents(allowance.id)

      obligated = results.select(&:obligated?)
      assert_equal expected_obligated, obligated.map { |r| r.obligation.id }.uniq.size
      assert_equal (0...expected_obligated).map { |n| allowance_cents - (n + 1) * EACH_CENTS }.sort,
        obligated.map(&:remaining_cents).sort,
        "each obligated result must report the remainder after its own obligation"
      results.reject(&:obligated?).each do |refused|
        assert_nil refused.obligation
        assert_equal allowance_cents - sum, refused.remaining_cents
      end
    end

    private

    # Raw DELETE: the append-only models refuse delete_all. Guarded so that a
    # missing table surfaces as the test's own failure, not a teardown error.
    def delete_ledger_rows!
      connection = ActiveRecord::Base.connection
      tenant = connection.quote(TENANT)
      [ OBLIGATIONS_TABLE, ALLOWANCES_TABLE ].each do |table|
        next unless connection.table_exists?(table)

        connection.execute("DELETE FROM #{table} WHERE tenant_identifier = #{tenant}")
      end
    end
  end
end
