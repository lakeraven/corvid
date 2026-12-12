# frozen_string_literal: true

module Corvid
  module Rcm
    # One X12 271 AAA code, classified for retry. This is not an eligibility
    # answer: nothing here says the patient is covered.
    #
    # `mapped?` is the load-bearing flag. It is true only for `:retryable`,
    # `:not_retryable`, and `:retry_once`. Nil, blank, and any code that is
    # not in the table are `:unmapped`. Absence is not a retry and not a
    # correctable-input claim — those are reserved for codes the table calls
    # `:not_retryable`.
    AaaClassification = Data.define(:code, :retry_class) do
      # The `:retryable` class only. `:retry_once` is its own class; `decide`
      # is what applies that single retry and the attempt ceiling.
      def retryable?
        retry_class == :retryable
      end

      def correctable_input?
        retry_class == :not_retryable
      end

      def mapped?
        retry_class == :retryable || retry_class == :not_retryable || retry_class == :retry_once
      end

      def unmapped?
        !mapped?
      end
    end

    # Whether to send the inquiry again, and how long to wait. No eligibility
    # field: a retry is not a coverage determination.
    AaaRetryDecision = Data.define(:retry, :delay, :reason, :classification) do
      def retry?
        self.retry
      end
    end

    # Which 271 AAA codes may be retried, and the wait before the next try.
    #
    # The table is the whole mapping. A code is normalised by stripping
    # leading and trailing ASCII whitespace from `to_s` and nothing else —
    # no padding, no alias — so "042" is not "42". Nil and blank normalise
    # to an empty string and are unmapped. An injected table is copied and
    # frozen; a default proc on the caller's hash cannot turn an unknown
    # code into a retry.
    class AaaRetryPolicy
      RETRY_CLASSES = %i[retryable not_retryable retry_once].freeze
      private_constant :RETRY_CLASSES

      # The only codes this slice classifies. Each comment is that code's
      # meaning and nothing more. Anything else is unmapped.
      TABLE = {
        # "Unable to Respond at Current Time"
        "42" => :retryable,
        # "No Response Received"
        "80" => :retryable,
        # "invalid subscriber ID"
        "72" => :not_retryable,
        # "invalid name"
        "73" => :not_retryable,
        # "subscriber not found"
        "75" => :not_retryable
      }.freeze

      def initialize(max_attempts: 4, base_delay: 1.0, max_delay: 60.0, rng: Random.new, table: TABLE)
        @max_attempts = positive_integer(max_attempts, "max_attempts")
        @base_delay = positive_finite_float(base_delay, "base_delay")
        @max_delay = positive_finite_float(max_delay, "max_delay")
        raise ArgumentError, "base_delay exceeds max_delay" if @base_delay > @max_delay
        raise ArgumentError, "rng must respond to #rand" unless rng.respond_to?(:rand)

        @rng = rng
        @table = copy_table(table)
      end

      def classify(code)
        normalized = normalize_code(code)
        return unmapped(normalized) if normalized.empty?

        retry_class = @table[normalized]
        return unmapped(normalized) if retry_class.nil?

        AaaClassification.new(code: normalized, retry_class: retry_class)
      end

      # `attempt` is the inquiry that just failed, counting from 1. A further
      # try is scheduled only when one is still inside `max_attempts`.
      def decide(code, attempt:)
        positive_integer(attempt, "attempt")
        classification = classify(code)
        reason = refusal_reason(classification, attempt)
        return refusal(classification, reason) unless reason.nil?

        AaaRetryDecision.new(
          retry: true,
          delay: full_jitter(attempt),
          reason: classification.retry_class,
          classification: classification
        )
      end

      private

      def normalize_code(code)
        code.to_s.sub(/\A[ \t\n\v\f\r]+/, "").sub(/[ \t\n\v\f\r]+\z/, "").dup.freeze
      end

      def unmapped(code)
        AaaClassification.new(code: code, retry_class: :unmapped)
      end

      def refusal_reason(classification, attempt)
        return :unmapped if classification.unmapped?
        return :correctable_input if classification.correctable_input?
        return :attempts_exhausted unless permits_retry?(classification, attempt)

        nil
      end

      def permits_retry?(classification, attempt)
        return false if attempt >= @max_attempts

        case classification.retry_class
        when :retryable then true
        when :retry_once then attempt == 1
        else false
        end
      end

      def refusal(classification, reason)
        AaaRetryDecision.new(
          retry: false,
          delay: nil,
          reason: reason,
          classification: classification
        )
      end

      # Full jitter: a unit-interval sample times the capped backoff span.
      def full_jitter(attempt)
        rng_unit_interval * backoff_span(attempt)
      end

      def rng_unit_interval
        sample = @rng.rand(1.0)
        return Float(sample) if unit_interval?(sample)

        raise ArgumentError, "rng sample must be a finite number in 0..1, got #{sample.class}"
      end

      def unit_interval?(sample)
        numeric = sample.is_a?(Integer) || sample.is_a?(Float)
        numeric && sample.finite? && sample.between?(0, 1)
      end

      # Double from `base_delay` and stop at `max_delay`. Building
      # `2**(attempt - 1)` would allocate a bignum, or overflow a Float to
      # Infinity, for a large attempt.
      def backoff_span(attempt)
        span = @base_delay
        (attempt - 1).times do
          span *= 2.0
          return @max_delay if span >= @max_delay
        end
        span
      end

      def copy_table(table)
        raise ArgumentError, "table must be a Hash, got #{table.class}" unless table.is_a?(Hash)

        table.each_with_object({}) do |(key, retry_class), copy|
          code = normalized_table_key(key)
          raise ArgumentError, "duplicate AAA code #{code.inspect}" if copy.key?(code)

          copy[code] = known_retry_class(retry_class)
        end.freeze
      end

      # Strip a String key. Anything that is not a non-blank String afterwards
      # is rejected — an Integer key is not coerced into a code.
      def normalized_table_key(key)
        code = key.strip if key.is_a?(String)
        return code.dup.freeze if code.is_a?(String) && !code.empty?

        raise ArgumentError, "AAA table key must be a non-blank String, got #{key.inspect}"
      end

      def known_retry_class(retry_class)
        return retry_class if RETRY_CLASSES.include?(retry_class)

        raise ArgumentError, "unknown AAA retry class #{retry_class.inspect}"
      end

      def positive_integer(value, label)
        return value if value.is_a?(Integer) && value.positive?

        raise ArgumentError, "#{label} must be a positive Integer, got #{value.inspect}"
      end

      def positive_finite_float(value, label)
        unless value.is_a?(Integer) || value.is_a?(Float)
          raise ArgumentError, "#{label} must be a positive finite number, got #{value.inspect}"
        end

        number = Float(value)
        return number if number.finite? && number.positive?

        raise ArgumentError, "#{label} must be a positive finite number, got #{value.inspect}"
      end
    end
  end
end
