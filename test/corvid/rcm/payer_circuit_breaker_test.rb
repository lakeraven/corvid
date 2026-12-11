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
end
