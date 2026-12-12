# frozen_string_literal: true

require "minitest/autorun"
require "corvid/rcm"

class Corvid::Rcm::AaaRetryPolicyTest < Minitest::Test
  def fixed_rng(fraction = 0.5)
    rng = Object.new
    rng.define_singleton_method(:rand) { |_max = 1.0| fraction }
    rng
  end

  def policy(overrides = {})
    defaults = {
      max_attempts: 4,
      base_delay: 1.0,
      max_delay: 60.0,
      rng: fixed_rng
    }
    Corvid::Rcm::AaaRetryPolicy.new(**defaults.merge(overrides))
  end

  def test_table_contains_only_issue_named_codes
    assert_equal %w[42 72 73 75 80], Corvid::Rcm::AaaRetryPolicy::TABLE.keys.sort
  end

  def test_classify_retryable_codes
    %w[42 80].each do |raw|
      [ raw, " #{raw} ", raw.to_i ].each do |input|
        c = policy.classify(input)

        assert_equal raw, c.code
        assert_equal :retryable, c.retry_class
        assert c.retryable?
        refute c.correctable_input?
        refute c.unmapped?
        assert c.mapped?
      end
    end
  end

  def test_classify_not_retryable_data_error_codes
    %w[72 73 75].each do |raw|
      c = policy.classify(raw)

      assert_equal raw, c.code
      assert_equal :not_retryable, c.retry_class
      refute c.retryable?
      assert c.correctable_input?
      refute c.unmapped?
      assert c.mapped?
    end
  end

  def test_classify_retry_once_via_injected_table
    once_policy = policy(table: { "99" => :retry_once })
    c = once_policy.classify("99")

    assert_equal "99", c.code
    assert_equal :retry_once, c.retry_class
    assert c.mapped?
  end

  def test_classify_unknown_nil_and_blank_as_unmapped
    [ nil, "", "  ", "41", "999" ].each do |input|
      c = policy.classify(input)

      assert_equal :unmapped, c.retry_class
      refute c.mapped?
      refute c.retryable?
      refute c.correctable_input?
      assert c.unmapped?
    end
  end

  def test_new_rejects_table_with_disallowed_retry_class
    assert_raises(ArgumentError) do
      Corvid::Rcm::AaaRetryPolicy.new(table: { "99" => :bogus })
    end
  end

  def test_new_rejects_invalid_max_attempts
    assert_raises(ArgumentError) { Corvid::Rcm::AaaRetryPolicy.new(max_attempts: 0) }
    assert_raises(ArgumentError) { Corvid::Rcm::AaaRetryPolicy.new(max_attempts: 1.5) }
  end

  def test_new_rejects_invalid_delays
    assert_raises(ArgumentError) { Corvid::Rcm::AaaRetryPolicy.new(base_delay: -1.0) }
    assert_raises(ArgumentError) { Corvid::Rcm::AaaRetryPolicy.new(max_delay: -1.0) }
    assert_raises(ArgumentError) { Corvid::Rcm::AaaRetryPolicy.new(base_delay: 0) }
    assert_raises(ArgumentError) { Corvid::Rcm::AaaRetryPolicy.new(base_delay: 0.0) }
    assert_raises(ArgumentError) do
      Corvid::Rcm::AaaRetryPolicy.new(base_delay: 10.0, max_delay: 5.0)
    end
  end

  def test_new_rejects_oversized_integers_not_finite_as_float
    assert_raises(ArgumentError) do
      Corvid::Rcm::AaaRetryPolicy.new(base_delay: 10**400, max_delay: 10**400)
    end
    assert_raises(ArgumentError) do
      Corvid::Rcm::AaaRetryPolicy.new(max_delay: 10**400)
    end
  end

  def test_decide_rejects_invalid_rng_samples
    invalid_samples = [ -0.1, 1.5, Float::NAN, Float::INFINITY, nil ]
    invalid_samples.each do |sample|
      rng = Object.new
      rng.define_singleton_method(:rand) { |_max = 1.0| sample }
      p = policy(rng: rng)
      assert_raises(ArgumentError) { p.decide("42", attempt: 1) }
    end
  end

  def test_decide_accepts_rng_sample_zero
    rng = fixed_rng(0.0)
    d = policy(rng: rng).decide("42", attempt: 1)
    assert d.retry?
    assert_in_delta 0.0, d.delay, 0.001
  end

  class RecordingRng
    attr_reader :rand_calls

    def initialize(fraction)
      @fraction = fraction
      @rand_calls = []
    end

    def rand(max = 1.0)
      @rand_calls << max
      @fraction
    end
  end

  def test_rng_consulted_with_one_point_zero_per_retrying_decide
    rng = RecordingRng.new(0.25)
    p = policy(rng: rng, base_delay: 2.0, max_delay: 60.0)
    d = p.decide("42", attempt: 1)

    assert d.retry?
    assert_equal [ 1.0 ], rng.rand_calls
    assert_in_delta 0.25 * 2.0, d.delay, 0.001

    rng.rand_calls.clear
    p.decide("42", attempt: 2)
    assert_equal [ 1.0 ], rng.rand_calls
  end

  def test_decide_delays_stay_within_backoff_span_for_seeded_rng
    p = Corvid::Rcm::AaaRetryPolicy.new(max_attempts: 10, rng: Random.new(1234))
    (1..6).each do |attempt|
      span = [ 1.0 * (2**(attempt - 1)), 60.0 ].min
      d = p.decide("42", attempt: attempt)
      assert d.retry?, "attempt #{attempt}"
      assert_operator d.delay, :>=, 0.0
      assert_operator d.delay, :<, span, "attempt #{attempt} span #{span}"
    end
  end

  def test_classify_strips_only_ascii_whitespace
    assert_equal :unmapped, policy.classify("42\0").retry_class
    nbsp = "\u00a042"
    assert_equal :unmapped, policy.classify(nbsp).retry_class
    assert_equal :retryable, policy.classify("\t42\n").retry_class
  end

  def test_classification_nil_retry_class_is_not_mapped
    begin
      c = Corvid::Rcm::AaaClassification.new(code: "1", retry_class: nil)
    rescue ArgumentError
      return
    end
    refute c.mapped?
    assert c.unmapped?
  end

  def test_decide_retryable_with_exponential_full_jitter
    p = policy(rng: fixed_rng(0.5))

    d1 = p.decide("42", attempt: 1)
    assert d1.retry?
    assert_in_delta 0.5, d1.delay, 0.001
    assert_equal :retryable, d1.reason
    assert_equal :retryable, d1.classification.retry_class

    d2 = p.decide("42", attempt: 2)
    assert d2.retry?
    assert_in_delta 1.0, d2.delay, 0.001

    d3 = p.decide("42", attempt: 3)
    assert d3.retry?
    assert_in_delta 2.0, d3.delay, 0.001
  end

  def test_decide_retryable_delay_caps_at_max_delay
    p = Corvid::Rcm::AaaRetryPolicy.new(
      max_attempts: 20,
      base_delay: 1.0,
      max_delay: 60.0,
      rng: fixed_rng(0.5)
    )

    d = p.decide("42", attempt: 10)
    assert d.retry?
    assert_in_delta 30.0, d.delay, 0.001
  end

  def test_decide_retryable_stops_when_attempts_exhausted
    p = policy(max_attempts: 4)
    d = p.decide("42", attempt: 4)

    refute d.retry?
    assert_nil d.delay
    assert_equal :attempts_exhausted, d.reason
  end

  def test_decide_retry_once_only_on_first_attempt
    p = policy(table: { "99" => :retry_once })

    d1 = p.decide("99", attempt: 1)
    assert d1.retry?
    assert_in_delta 0.5, d1.delay, 0.001
    assert_equal :retry_once, d1.reason

    d2 = p.decide("99", attempt: 2)
    refute d2.retry?
    assert_nil d2.delay
    assert_equal :attempts_exhausted, d2.reason
  end

  def test_decide_not_retryable_surfaces_correctable_input
    d = policy.decide("72", attempt: 1)

    refute d.retry?
    assert_nil d.delay
    assert_equal :correctable_input, d.reason
    assert d.classification.correctable_input?
  end

  def test_decide_unmapped_never_retries
    d = policy.decide(nil, attempt: 1)

    refute d.retry?
    assert_nil d.delay
    assert_equal :unmapped, d.reason
  end

  def test_decide_rejects_invalid_attempt
    p = policy
    [ 0, -1, nil, 1.5, "1" ].each do |bad|
      assert_raises(ArgumentError) { p.decide("42", attempt: bad) }
    end
  end

  def test_retry_decision_has_no_eligibility_fields
    d = policy.decide("42", attempt: 1)

    refute_respond_to d, :eligible?
    refute_respond_to d, :eligible
    assert_kind_of Corvid::Rcm::AaaRetryDecision, d
  end
end
