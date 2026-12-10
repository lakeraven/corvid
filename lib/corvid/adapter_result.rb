# frozen_string_literal: true

require "net/protocol"
require "socket"
require "timeout"

module Corvid
  # Fail-closed outcome of one adapter write.
  #
  # Absence of an answer is never success. Only the exact object `true` is a
  # successful write. `false`, `nil`, and any other return are failures with a
  # code and a retryable flag, so a missing or oddly shaped answer cannot be
  # read as a completed EHR update.
  AdapterResult = Data.define(:success, :code, :message, :retryable, :context) do
    # Network failures a caller can retry. Everything else, including an
    # ordinary RuntimeError, stays non-retryable.
    # const_set: an assignment in this block is lexically scoped to Corvid.
    const_set(:TRANSIENT_NETWORK_ERRORS, [
      Timeout::Error,
      Errno::ECONNREFUSED,
      Errno::ECONNRESET,
      Net::OpenTimeout,
      Net::ReadTimeout,
      SocketError
    ].freeze)

    def initialize(success:, code:, message:, retryable:, context:)
      unless success.equal?(true) || success.equal?(false)
        raise ArgumentError, "success must be true or false"
      end
      unless retryable.equal?(true) || retryable.equal?(false)
        raise ArgumentError, "retryable must be true or false"
      end
      raise ArgumentError, "code must be a Symbol" unless code.is_a?(Symbol)
      raise ArgumentError, "context must be a Hash" unless context.is_a?(Hash)

      super(success:, code:, message:, retryable:, context: context.dup.freeze)
    end

    def self.success(context: {})
      new(success: true, code: :ok, message: nil, retryable: false, context: context)
    end

    def self.failure(code:, message:, retryable: false, context: {})
      raise ArgumentError, "failure cannot use code :ok" if code == :ok

      new(success: false, code: code, message: message, retryable: retryable, context: context)
    end

    # `true` is the only success. An AdapterResult is returned unchanged.
    # Any other object is a failure, and only its class name is kept.
    def self.from_write(value, operation:)
      return value if value.is_a?(self)

      context = { operation: operation }
      return success(context: context) if value.equal?(true)
      return rejected_write(context) if value.equal?(false)
      return unanswered_write(context) if value.nil?

      unexpected_write(value, operation)
    end

    def self.from_exception(error, operation:)
      failure(
        code: :exception,
        message: Corvid.sanitize_phi(error.message),
        retryable: transient_network_error?(error),
        context: { operation: operation, error_class: error.class.name }
      )
    end

    def success? = success == true

    def failure? = !success?

    def retryable? = retryable == true

    # Flat hash for a log line. Context is merged as-is; callers must not
    # have put the raw adapter value in it.
    def to_log_h
      { success: success, code: code, message: message, retryable: retryable }.merge(context)
    end

    def self.rejected_write(context)
      failure(code: :rejected, message: "Adapter rejected the write", context: context)
    end

    def self.unanswered_write(context)
      failure(
        code: :no_answer,
        message: "Adapter returned no answer",
        retryable: true,
        context: context
      )
    end

    def self.unexpected_write(value, operation)
      failure(
        code: :unexpected_return,
        message: "Unexpected adapter return",
        context: { operation: operation, returned_class: value.class.name }
      )
    end

    def self.transient_network_error?(error)
      self::TRANSIENT_NETWORK_ERRORS.any? { |klass| error.is_a?(klass) }
    end
    private_class_method :rejected_write, :unanswered_write, :unexpected_write, :transient_network_error?
  end
end
