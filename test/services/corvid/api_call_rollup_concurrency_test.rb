# frozen_string_literal: true

require "test_helper"

module Corvid
  class ApiCallRollupConcurrencyTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    TENANT = "tnt_rollup_conc"
    YEAR = 2025
    MONTH = 3
    LOCK_KEY = "corvid.api_call_rollup:#{TENANT}:#{YEAR}:#{MONTH}"
    JOIN_TIMEOUT = 15

    setup do
      delete_tenant_rows!
      seed_month!
    end

    teardown do
      delete_tenant_rows!
    end

    test "two simultaneous first-time roll-ups serialise and neither doubles nor collides" do
      barrier = Queue.new
      threads = 2.times.map do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            with_lock_timeout do
              barrier.pop
              roll_up!
            end
          end
        end
      end
      2.times { barrier << :go }

      results = threads.map { |t| join_value(t) }

      results.each do |r|
        assert_equal :rolled_up, r.status
        assert_equal 6, r.source_calls
      end
      ActiveRecord::Base.uncached do
        with_tenant(TENANT) do
          assert_equal 1, Corvid::ApiCallRollupPeriod.where(year: YEAR, month: MONTH).count
          assert_equal 6, Corvid::ApiCallRollupPeriod.find_by!(year: YEAR, month: MONTH).source_calls
          assert_equal expected_tuples, rollup_tuples
          assert_equal log_counts, rollup_tuples.to_h { |(a, e, n)| [ [ a, e ], n ] }
        end
      end
    end

    test "a roll-up waits on a held tenant-month advisory lock and finishes after it is released" do
      held = Queue.new
      release = Queue.new
      holder = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            ActiveRecord::Base.connection.select_value(
              ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(hashtextextended(?, 0))", LOCK_KEY ])
            )
            held << :held
            release.pop
          end
        end
      end
      assert_equal :held, Timeout.timeout(JOIN_TIMEOUT) { held.pop }

      worker_pid = Queue.new
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          with_lock_timeout do
            worker_pid << ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
            roll_up!
          end
        end
      end
      pid = Timeout.timeout(JOIN_TIMEOUT) { worker_pid.pop }

      sleep 0.3
      assert worker.alive?, "roll_up! finished while another session held the tenant-month lock"
      assert waiting_advisory_lock?(pid), "expected pg_locks to show the roll-up waiting on an advisory lock"
      ActiveRecord::Base.uncached { with_tenant(TENANT) { assert_equal 0, Corvid::ApiCallRollupPeriod.count } }

      release << :go
      join_value(holder)
      result = join_value(worker)

      assert_equal 6, result.source_calls
      ActiveRecord::Base.uncached { with_tenant(TENANT) { assert_equal 1, Corvid::ApiCallRollupPeriod.count } }
    ensure
      release << :go if holder&.alive?
      [ holder, worker ].compact.each { |t| t.join(JOIN_TIMEOUT) || t.kill }
    end

    private

    def roll_up!
      Corvid::ApiCallRollupService.roll_up!(tenant: TENANT, year: YEAR, month: MONTH, now: Time.zone.local(YEAR, 6, 1))
    end

    def seed_month!
      with_tenant(TENANT) do
        at = Time.zone.local(YEAR, MONTH, 10, 9)
        3.times { |i| Corvid::ApiCallLog.create!(api_name: "pas", endpoint: "submit", patient_identifier: "pt_syn_conc_#{i}", called_at: at) }
        2.times { |i| Corvid::ApiCallLog.create!(api_name: "pas", endpoint: "read", patient_identifier: "pt_syn_conc_#{i}", called_at: at) }
        Corvid::ApiCallLog.create!(api_name: "patient_access", endpoint: "read", patient_identifier: "pt_syn_conc_0", called_at: at)
      end
    end

    def expected_tuples
      [ [ "pas", "read", 2 ], [ "pas", "submit", 3 ], [ "patient_access", "read", 1 ] ]
    end

    def rollup_tuples
      Corvid::ApiCallRollup.where(year: YEAR, month: MONTH).order(:api_name, :endpoint).pluck(:api_name, :endpoint, :total_calls)
    end

    def log_counts
      window = Time.zone.local(YEAR, MONTH, 1)...Time.zone.local(YEAR, MONTH + 1, 1)
      Corvid::ApiCallLog.where(called_at: window).group(:api_name, :endpoint).count
    end

    def waiting_advisory_lock?(pid)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      loop do
        waiting = ActiveRecord::Base.uncached do
          ActiveRecord::Base.connection.select_value(
            ActiveRecord::Base.sanitize_sql_array([
              "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND pid = ?", pid
            ])
          ).to_i
        end
        return true if waiting.positive?
        return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.05
      end
    end

    def with_lock_timeout
      ActiveRecord::Base.connection.execute("SET lock_timeout = '10s'")
      yield
    ensure
      ActiveRecord::Base.connection.execute("RESET lock_timeout")
    end

    def join_value(thread)
      assert thread.join(JOIN_TIMEOUT), "thread did not finish within #{JOIN_TIMEOUT}s"
      thread.value
    end

    def delete_tenant_rows!
      Corvid::ApiCallRollup.unscoped.where(tenant_identifier: TENANT).delete_all
      Corvid::ApiCallRollupPeriod.unscoped.where(tenant_identifier: TENANT).delete_all
      Corvid::ApiCallLog.unscoped.where(tenant_identifier: TENANT).delete_all
    end
  end
end
