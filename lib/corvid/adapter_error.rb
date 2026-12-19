# frozen_string_literal: true

module Corvid
  # Failure from an EHR adapter call. Callers distinguish a retryable
  # outage from a write the adapter will never accept.
  class AdapterError < StandardError
    # Temporary failure (timeout, connection reset, 503). Safe to retry.
    class Transient < AdapterError; end

    # The adapter rejected the write and a retry will not succeed.
    class Permanent < AdapterError; end
  end
end
