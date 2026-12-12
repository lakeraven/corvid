# frozen_string_literal: true

module Corvid
  module Rcm
    # Per-payer gate for a future eligibility inquiry. `allow?` means a call
    # may be attempted. A payer we have never seen is closed, which only means
    # there is no failure history — it is not an eligibility determination.
    #
    # Each payer's state is a consecutive retryable-failure count and two
    # monotonic deadlines, keyed by a frozen copy of the payer id with
    # leading and trailing ASCII whitespace removed. Case is preserved.
    # Nothing else is stored. One mutex covers that hash. The clock is read
    # inside the mutex, before any state change, and `allow?` checks and
    # claims the single half-open probe in the same critical section.
    #
    # A reading whose deadline would not be finite or would not advance is
    # refused and leaves state unchanged. A probe that is admitted and then
    # never recorded is replaced only after another full cooldown measured
    # from its admission. A retryable failure that arrives while the circuit
    # is already open — a late in-flight answer — does not move the open
    # deadline. A success that arrives in the open window is ignored.
    # Data-error and unmapped AAA answers are "the payer answered" and are
    # recorded with `record_success`.
    class PayerCircuitBreaker
      # Shortest open window that still separates a trip from the next probe.
      MIN_COOLDOWN = 0.001

      # failures: consecutive retryable failures since the last success.
      # open_until: monotonic time the open window ends; nil while closed.
      # probe_until: monotonic time the half-open probe expires; nil if none.
      PayerState = Struct.new(:failures, :open_until, :probe_until, keyword_init: true)
      private_constant :PayerState

      def initialize(failure_threshold: 5, cooldown: 300.0,
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @failure_threshold = positive_integer(failure_threshold, "failure_threshold")
        @cooldown = cooldown_duration(cooldown)
        raise ArgumentError, "clock must respond to #call" unless clock.respond_to?(:call)

        @clock = clock
        @mutex = Mutex.new
        @payers = {}
      end

      def state(payer_id)
        with_payer(payer_id) { |key| circuit_state(@payers[key]) }
      end

      # Closed payers are allowed through. An open window refuses. After the
      # cooldown, the first caller claims the only probe; everyone else waits
      # until that probe is recorded or its own cooldown expires.
      def allow?(payer_id)
        with_payer(payer_id) { |key| claim_or_allow(@payers[key]) }
      end

      def record_retryable_failure(payer_id)
        with_payer(payer_id) { |key| note_failure(key) }
      end

      # Ignored while the open window is still running; otherwise clears the payer.
      def record_success(payer_id)
        with_payer(payer_id) { |key| note_success(key) }
      end

      # The open deadline while the circuit is open, otherwise nil. Half-open
      # is not open, so a probe in flight does not surface a deadline.
      def open_until(payer_id)
        with_payer(payer_id) { |key| visible_open_until(@payers[key]) }
      end

      private

      # The id is validated and stripped before the lock so a bad argument
      # cannot block other payers. The key is a frozen copy of the stripped
      # id; the caller's string is not stored.
      def with_payer(payer_id)
        key = payer_key(payer_id)
        @mutex.synchronize { yield key }
      end

      def payer_key(payer_id)
        key = stripped_payer_id(payer_id)
        return key.freeze unless key.nil? || key.empty?

        raise ArgumentError, "payer_id must be a non-blank String, got #{payer_id.inspect}"
      end

      def stripped_payer_id(payer_id)
        return unless payer_id.is_a?(String)

        payer_id.sub(/\A[ \t\n\v\f\r]+/, "").sub(/[ \t\n\v\f\r]+\z/, "").dup
      end

      def circuit_state(entry)
        return :closed if entry.nil? || entry.open_until.nil?

        still_open?(entry, monotonic_now) ? :open : :half_open
      end

      def claim_or_allow(entry)
        return true if entry.nil? || entry.open_until.nil?

        now = monotonic_now
        return false if still_open?(entry, now)
        return false if probe_in_flight?(entry, now)

        # Validate before the claim is stored. A refused deadline leaves the
        # previous probe, if any, in place.
        entry.probe_until = deadline_from(now)
        true
      end

      def note_failure(key)
        # Invalid readings, and deadlines that would not be finite or would
        # not advance, raise before the count or the payer entry changes.
        now = monotonic_now
        deadline = deadline_from(now)
        entry = (@payers[key] ||= new_payer_state)
        entry.failures += 1
        # Already open: leave the deadline where it is. Refreshing it from
        # this late answer would push recovery further out.
        return if still_open?(entry, now)
        return if entry.failures < @failure_threshold && entry.open_until.nil?

        trip(entry, deadline)
      end

      def note_success(key)
        entry = @payers[key]
        return if entry.nil? || within_open_window?(entry)

        @payers.delete(key)
      end

      def within_open_window?(entry)
        return false if entry.open_until.nil?

        still_open?(entry, monotonic_now)
      end

      def visible_open_until(entry)
        return nil if entry.nil? || entry.open_until.nil?

        still_open?(entry, monotonic_now) ? entry.open_until : nil
      end

      def still_open?(entry, now)
        !entry.open_until.nil? && now < entry.open_until
      end

      def probe_in_flight?(entry, now)
        !entry.probe_until.nil? && now < entry.probe_until
      end

      def trip(entry, deadline)
        entry.open_until = deadline
        entry.probe_until = nil
      end

      def new_payer_state
        PayerState.new(failures: 0, open_until: nil, probe_until: nil)
      end

      def monotonic_now
        now = @clock.call
        return now if finite_time?(now)

        raise ArgumentError, "clock must return a finite Integer or Float, got #{now.class}"
      end

      # Infinity compares greater than every integer, so finiteness is first.
      def deadline_from(now)
        deadline = now + @cooldown
        return deadline if finite_time?(deadline) && deadline > now

        raise ArgumentError, "deadline is not finite or does not advance past the clock reading, got #{now.class}"
      end

      def finite_time?(now)
        (now.is_a?(Integer) || now.is_a?(Float)) && now.finite?
      end

      def positive_integer(value, label)
        return value if value.is_a?(Integer) && value.positive?

        raise ArgumentError, "#{label} must be a positive Integer, got #{value.inspect}"
      end

      def cooldown_duration(value)
        unless value.is_a?(Integer) || value.is_a?(Float)
          raise ArgumentError, "cooldown must be a finite number >= #{MIN_COOLDOWN}, got #{value.inspect}"
        end

        number = Float(value)
        return number if number.finite? && number >= MIN_COOLDOWN

        raise ArgumentError, "cooldown must be a finite number >= #{MIN_COOLDOWN}, got #{value.inspect}"
      end
    end
  end
end
