# frozen_string_literal: true

module Corvid
  module Rcm
    # Per-payer gate for a future eligibility inquiry. `allow?` means a call
    # may be attempted. A payer we have never seen is closed, which only means
    # there is no failure history — it is not an eligibility determination.
    #
    # Each payer's state is a consecutive retryable-failure count and two
    # monotonic timestamps, keyed by a frozen copy of the payer id. Nothing
    # else is stored. One mutex covers that hash. The clock is read inside
    # the mutex, and `allow?` checks and claims the single half-open probe
    # in the same critical section.
    #
    # A probe that is admitted and then never recorded is replaced only after
    # another full cooldown measured from its admission. A retryable failure
    # that arrives while the circuit is already open — a late in-flight
    # answer — does not move the open deadline.
    class PayerCircuitBreaker
      # failures: consecutive retryable failures since the last success.
      # open_until: monotonic time the open window ends; nil while closed.
      # probe_at: monotonic time the half-open probe was admitted; nil if none.
      PayerState = Struct.new(:failures, :open_until, :probe_at, keyword_init: true)
      private_constant :PayerState

      def initialize(failure_threshold: 5, cooldown: 300.0,
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @failure_threshold = positive_integer(failure_threshold, "failure_threshold")
        @cooldown = positive_number(cooldown, "cooldown")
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

      def record_success(payer_id)
        with_payer(payer_id) { |key| @payers.delete(key) }
      end

      # The open deadline while the circuit is open, otherwise nil. Half-open
      # is not open, so a probe in flight does not surface a deadline.
      def open_until(payer_id)
        with_payer(payer_id) { |key| visible_open_until(@payers[key]) }
      end

      private

      # The id is validated before the lock so a bad argument cannot block
      # other payers. The key is a frozen copy; the caller's string is not stored.
      def with_payer(payer_id)
        key = payer_key(payer_id)
        @mutex.synchronize { yield key }
      end

      def payer_key(payer_id)
        unless payer_id.is_a?(String) && !payer_id.strip.empty?
          raise ArgumentError, "payer_id must be a non-blank String, got #{payer_id.inspect}"
        end

        payer_id.dup.freeze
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

        entry.probe_at = now
        true
      end

      def note_failure(key)
        now = monotonic_now
        entry = (@payers[key] ||= new_payer_state)
        entry.failures += 1
        # Already open: leave the deadline where it is. Refreshing it from
        # this late answer would push recovery further out.
        return if still_open?(entry, now)
        return if entry.failures < @failure_threshold && entry.open_until.nil?

        trip(entry, now)
      end

      def visible_open_until(entry)
        return nil if entry.nil? || entry.open_until.nil?

        still_open?(entry, monotonic_now) ? entry.open_until : nil
      end

      def still_open?(entry, now)
        !entry.open_until.nil? && now < entry.open_until
      end

      def probe_in_flight?(entry, now)
        !entry.probe_at.nil? && now < entry.probe_at + @cooldown
      end

      def trip(entry, now)
        entry.open_until = now + @cooldown
        entry.probe_at = nil
      end

      def new_payer_state
        PayerState.new(failures: 0, open_until: nil, probe_at: nil)
      end

      def monotonic_now
        @clock.call
      end

      def positive_integer(value, label)
        return value if value.is_a?(Integer) && value.positive?

        raise ArgumentError, "#{label} must be a positive Integer, got #{value.inspect}"
      end

      def positive_number(value, label)
        return value if finite_real?(value) && value.positive?

        raise ArgumentError, "#{label} must be a positive finite number, got #{value.inspect}"
      end

      def finite_real?(value)
        (value.is_a?(Integer) || value.is_a?(Float)) && value.finite?
      end
    end
  end
end
