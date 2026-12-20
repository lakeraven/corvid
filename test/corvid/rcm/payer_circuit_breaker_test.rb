# frozen_string_literal: true

require "minitest/autorun"
require "corvid/rcm"

class Corvid::Rcm::PayerCircuitBreakerTest < Minitest::Test
  class FakeClock
    attr_reader :now

    def initialize(start = 0.0)
      @now = start.to_f
    end

    def call
      @now
    end

    def advance(seconds)
      @now += seconds.to_f
    end
  end

  class SwitchableClock
    attr_reader :now

    def initialize(start = 0.0)
      @now = start.to_f
      @inject_bad = false
      @bad_value = nil
    end

    def call
      return @bad_value if @inject_bad

      @now
    end

    def advance(seconds)
      @now += seconds.to_f
    end

    def use_good_time!
      @inject_bad = false
    end

    def use_bad_time!(value)
      @inject_bad = true
      @bad_value = value
    end
  end

  class YieldingClock
    attr_reader :now

    def initialize(start = 0.0)
      @now = start.to_f
    end

    def call
      3.times { Thread.pass }
      @now
    end

    def advance(seconds)
      @now += seconds.to_f
    end
  end

  def breaker(overrides = {})
    clock = FakeClock.new
    defaults = { failure_threshold: 5, cooldown: 300.0, clock: clock.method(:call) }
    b = Corvid::Rcm::PayerCircuitBreaker.new(**defaults.merge(overrides))
    [ b, clock ]
  end

  def assert_invalid_payer_id_raises(breaker_instance)
    [ nil, "", "  ", 123, :PAYER_A ].each do |bad|
      assert_raises(ArgumentError) { yield(breaker_instance, bad) }
    end
  end

  def test_new_rejects_invalid_failure_threshold
    clock = -> { 0.0 }
    assert_raises(ArgumentError) do
      Corvid::Rcm::PayerCircuitBreaker.new(failure_threshold: 0, clock: clock)
    end
    assert_raises(ArgumentError) do
      Corvid::Rcm::PayerCircuitBreaker.new(failure_threshold: 1.5, clock: clock)
    end
  end

  def test_new_rejects_invalid_cooldown
    clock = -> { 0.0 }
    assert_raises(ArgumentError) do
      Corvid::Rcm::PayerCircuitBreaker.new(cooldown: 0, clock: clock)
    end
    assert_raises(ArgumentError) do
      Corvid::Rcm::PayerCircuitBreaker.new(cooldown: -1.0, clock: clock)
    end
    assert_raises(ArgumentError) do
      Corvid::Rcm::PayerCircuitBreaker.new(cooldown: 1e-12, clock: clock)
    end
    assert_raises(ArgumentError) do
      Corvid::Rcm::PayerCircuitBreaker.new(cooldown: 0.0009, clock: clock)
    end
    assert_raises(ArgumentError) do
      Corvid::Rcm::PayerCircuitBreaker.new(cooldown: 10**400, clock: clock)
    end
    Corvid::Rcm::PayerCircuitBreaker.new(cooldown: 0.001, clock: clock)
  end

  def test_unknown_payer_starts_closed_and_allowed
    b, = breaker
    assert_equal :closed, b.state("PAYER-A")
    assert b.allow?("PAYER-A")
  end

  def test_public_methods_reject_invalid_payer_id
    b, = breaker

    assert_invalid_payer_id_raises(b) { |brk, id| brk.state(id) }
    assert_invalid_payer_id_raises(b) { |brk, id| brk.allow?(id) }
    assert_invalid_payer_id_raises(b) { |brk, id| brk.record_retryable_failure(id) }
    assert_invalid_payer_id_raises(b) { |brk, id| brk.record_success(id) }
    assert_invalid_payer_id_raises(b) { |brk, id| brk.open_until(id) }
  end

  def test_consecutive_failures_open_circuit
    b, = breaker(failure_threshold: 3)
    payer = "PAYER-A"

    2.times { b.record_retryable_failure(payer) }
    assert_equal :closed, b.state(payer)
    assert b.allow?(payer)

    b.record_retryable_failure(payer)
    assert_equal :open, b.state(payer)
    refute b.allow?(payer)
  end

  def test_non_consecutive_failures_do_not_open
    b, = breaker(failure_threshold: 3)
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    b.record_retryable_failure(payer)
    b.record_success(payer)
    b.record_retryable_failure(payer)
    b.record_retryable_failure(payer)

    assert_equal :closed, b.state(payer)
    assert b.allow?(payer)
  end

  def test_success_resets_consecutive_failure_count
    b, = breaker(failure_threshold: 2)
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    b.record_success(payer)
    b.record_retryable_failure(payer)

    assert_equal :closed, b.state(payer)
  end

  def test_open_until_while_open_else_nil
    b, clock = breaker(failure_threshold: 1, cooldown: 300.0)
    payer = "PAYER-A"
    opened_at = clock.now

    b.record_retryable_failure(payer)
    assert_equal :open, b.state(payer)
    assert_in_delta opened_at + 300.0, b.open_until(payer), 0.001

    clock.advance(300.0)
    b.allow?(payer) # admit half-open probe
    assert_nil b.open_until(payer)
  end

  def test_half_open_admits_exactly_one_probe_until_outcome
    b, clock = breaker(failure_threshold: 1, cooldown: 100.0)
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    refute b.allow?(payer)

    clock.advance(100.0)
    assert_equal :half_open, b.state(payer)
    assert b.allow?(payer), "first probe after cooldown"
    refute b.allow?(payer), "second call before outcome"
    refute b.allow?(payer)
  end

  def test_successful_half_open_probe_closes_circuit
    b, clock = breaker(failure_threshold: 1, cooldown: 100.0)
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    clock.advance(100.0)
    assert b.allow?(payer)
    b.record_success(payer)

    assert_equal :closed, b.state(payer)
    assert b.allow?(payer)
  end

  def test_failed_half_open_probe_reopens_with_fresh_cooldown
    b, clock = breaker(failure_threshold: 1, cooldown: 100.0)
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    clock.advance(100.0)
    assert b.allow?(payer)
    b.record_retryable_failure(payer)

    assert_equal :open, b.state(payer)
    refute b.allow?(payer)

    clock.advance(50.0)
    refute b.allow?(payer)

    clock.advance(50.0)
    assert b.allow?(payer), "new probe after full cooldown from reopen"
  end

  def test_lost_probe_admits_new_probe_after_another_cooldown
    b, clock = breaker(failure_threshold: 1, cooldown: 100.0)
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    clock.advance(100.0)
    assert b.allow?(payer), "first probe"
    refute b.allow?(payer)

    clock.advance(100.0)
    assert b.allow?(payer), "replacement probe after lost outcome"
  end

  def test_payers_are_isolated
    b, = breaker(failure_threshold: 1)
    b.record_retryable_failure("PAYER-A")

    assert_equal :open, b.state("PAYER-A")
    assert_equal :closed, b.state("PAYER-B")
    refute b.allow?("PAYER-A")
    assert b.allow?("PAYER-B")
  end

  def test_concurrent_half_open_probe_admits_only_one
    clock = FakeClock.new
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 1,
      cooldown: 1.0,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    clock.advance(1.0)

    results = []
    threads = Array.new(20) do
      Thread.new { results << b.allow?(payer) }
    end
    threads.each(&:join)

    assert_equal 1, results.count(true)
    assert_equal 19, results.count(false)
  end

  def test_concurrent_failures_do_not_lose_updates
    clock = FakeClock.new
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 50,
      cooldown: 60.0,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    threads = Array.new(50) do
      Thread.new { b.record_retryable_failure(payer) }
    end
    threads.each(&:join)

    assert_equal :open, b.state(payer)
  end

  def test_success_while_open_before_cooldown_is_ignored
    b, clock = breaker(failure_threshold: 2, cooldown: 100.0)
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    b.record_retryable_failure(payer)
    assert_equal :open, b.state(payer)
    deadline = b.open_until(payer)

    clock.advance(10.0)
    b.record_success(payer)
    assert_equal :open, b.state(payer)
    refute b.allow?(payer)
    assert_in_delta deadline, b.open_until(payer), 0.001

    clock.advance(90.0)
    assert_equal :half_open, b.state(payer)
    assert b.allow?(payer)
    b.record_success(payer)
    assert_equal :closed, b.state(payer)
    assert b.allow?(payer)
  end

  def test_failure_while_open_does_not_move_open_until
    b, clock = breaker(failure_threshold: 2, cooldown: 100.0)
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    b.record_retryable_failure(payer)
    deadline = b.open_until(payer)

    clock.advance(50.0)
    b.record_retryable_failure(payer)
    assert_in_delta deadline, b.open_until(payer), 0.001

    clock.advance(50.0)
    assert b.allow?(payer), "probe admitted after full cooldown from trip"
  end

  def test_payer_id_stripped_for_failure_accounting_not_case_folded
    b, = breaker(failure_threshold: 2)
    b.record_retryable_failure("PAYER-A")
    b.record_retryable_failure(" PAYER-A ")

    assert_equal :open, b.state(" PAYER-A\t")
    assert_equal :closed, b.state("payer-a")
  end

  def test_record_failure_rejects_bad_clock_and_preserves_state
    clock = SwitchableClock.new
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 2,
      cooldown: 60.0,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    assert_equal :closed, b.state(payer)

    clock.use_bad_time!(nil)
    assert_raises(ArgumentError) { b.record_retryable_failure(payer) }
    clock.use_good_time!

    assert_equal :closed, b.state(payer)
    b.record_retryable_failure(payer)
    assert_equal :open, b.state(payer)
  end

  def test_record_failure_rejects_nan_clock
    clock = SwitchableClock.new
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 2,
      cooldown: 60.0,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    clock.use_bad_time!(Float::NAN)
    assert_raises(ArgumentError) { b.record_retryable_failure(payer) }
    clock.use_good_time!
    assert_equal :closed, b.state(payer)
    b.record_retryable_failure(payer)
    assert_equal :open, b.state(payer)
  end

  def concurrent_start(queue, count)
    threads = Array.new(count) do
      Thread.new do
        queue.pop
        yield
      end
    end
    count.times { queue << true }
    threads
  end

  def test_concurrent_half_open_with_yielding_clock_admits_only_one
    5.times do
      clock = YieldingClock.new
      b = Corvid::Rcm::PayerCircuitBreaker.new(
        failure_threshold: 1,
        cooldown: 1.0,
        clock: clock.method(:call)
      )
      payer = "PAYER-A"
      b.record_retryable_failure(payer)
      clock.advance(1.0)

      results = []
      queue = Queue.new
      threads = concurrent_start(queue, 20) { results << b.allow?(payer) }
      threads.each(&:join)

      assert_equal 1, results.count(true), "expected exactly one admitted probe"
      assert_equal 19, results.count(false)
    end
  end

  def test_concurrent_failures_with_yielding_clock_threshold_exact
    5.times do
      clock = YieldingClock.new
      b = Corvid::Rcm::PayerCircuitBreaker.new(
        failure_threshold: 50,
        cooldown: 60.0,
        clock: clock.method(:call)
      )
      payer = "PAYER-A"
      queue = Queue.new
      threads = concurrent_start(queue, 50) { b.record_retryable_failure(payer) }
      threads.each(&:join)

      assert_equal :open, b.state(payer)
    end
  end

  def test_concurrent_failures_with_yielding_clock_one_below_threshold_then_trip
    5.times do
      clock = YieldingClock.new
      b = Corvid::Rcm::PayerCircuitBreaker.new(
        failure_threshold: 51,
        cooldown: 60.0,
        clock: clock.method(:call)
      )
      payer = "PAYER-A"
      queue = Queue.new
      threads = concurrent_start(queue, 50) { b.record_retryable_failure(payer) }
      threads.each(&:join)

      assert_equal :closed, b.state(payer)
      b.record_retryable_failure(payer)
      assert_equal :open, b.state(payer)
    end
  end

  def test_trip_rejects_huge_integer_open_deadline_and_preserves_state
    clock = SwitchableClock.new(0.0)
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 2,
      cooldown: 300.0,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    assert_equal :closed, b.state(payer)

    clock.use_bad_time!(10**400)
    assert_raises(ArgumentError) { b.record_retryable_failure(payer) }
    clock.use_good_time!

    assert_equal :closed, b.state(payer)
    assert_nil b.open_until(payer)

    b.record_retryable_failure(payer)
    assert_equal :open, b.state(payer)
  end

  def test_trip_rejects_absorbed_float_open_deadline_and_preserves_state
    clock = SwitchableClock.new(0.0)
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 1,
      cooldown: 0.001,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    clock.use_bad_time!(1e300)
    assert_raises(ArgumentError) { b.record_retryable_failure(payer) }
    clock.use_good_time!

    assert_equal :closed, b.state(payer)
    assert_nil b.open_until(payer)
  end

  def test_rejected_deadline_does_not_count_toward_threshold
    clock = SwitchableClock.new(0.0)
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 3,
      cooldown: 300.0,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    b.record_retryable_failure(payer)

    clock.use_bad_time!(10**400)
    error = assert_raises(ArgumentError) { b.record_retryable_failure(payer) }
    assert_match(/not finite|does not advance/, error.message)
    assert_operator error.message.bytesize, :<, 200
    clock.use_good_time!

    b.record_retryable_failure(payer)
    assert_equal :closed, b.state(payer)

    b.record_retryable_failure(payer)
    assert_equal :open, b.state(payer)
  end

  def test_allow_rejects_non_finite_probe_deadline_and_preserves_claim
    clock = SwitchableClock.new(0.0)
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 1,
      cooldown: 300.0,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    assert_equal :open, b.state(payer)

    clock.use_bad_time!(10**400)
    assert_raises(ArgumentError) { b.allow?(payer) }
    clock.use_good_time!

    clock.advance(301.0)
    assert_equal :half_open, b.state(payer)
    assert b.allow?(payer), "first probe after bad reading rejected"
    refute b.allow?(payer), "probe already claimed"
  end

  def test_allow_rejects_absorbed_probe_deadline_and_preserves_claim
    clock = SwitchableClock.new(0.0)
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 1,
      cooldown: 0.001,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    clock.advance(0.001)
    assert_equal :half_open, b.state(payer)

    clock.use_bad_time!(1e300)
    assert_raises(ArgumentError) { b.allow?(payer) }
    clock.use_good_time!

    clock.advance(0.001)
    assert b.allow?(payer), "first probe after bad reading rejected"
    refute b.allow?(payer), "probe already claimed"
  end

  def test_large_safe_clock_readings_trip_and_recover_normally
    clock = SwitchableClock.new(1e12)
    b = Corvid::Rcm::PayerCircuitBreaker.new(
      failure_threshold: 1,
      cooldown: 300.0,
      clock: clock.method(:call)
    )
    payer = "PAYER-A"

    b.record_retryable_failure(payer)
    assert_equal :open, b.state(payer)
    assert_in_delta 1e12 + 300.0, b.open_until(payer), 0.001

    clock.advance(300.0)
    assert b.allow?(payer)
    refute b.allow?(payer)

    b.record_success(payer)
    assert_equal :closed, b.state(payer)
    assert b.allow?(payer)
  end
end
