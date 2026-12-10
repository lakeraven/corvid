# frozen_string_literal: true

require "net/protocol"
require "socket"
require "timeout"
require "corvid/configuration"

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
      raise ArgumentError, "success is true only when code is :ok" unless true.equal?(success) == code.equal?(:ok)
      raise ArgumentError, "message must be nil or a String" unless nil.equal?(message) || message.is_a?(String)
      raise ArgumentError, "success may not be retryable" if success && retryable

      super(success:, code:, message: message&.dup&.freeze, retryable:, context: context.dup.freeze)
    end

    def self.success(context: {})
      new(success: true, code: :ok, message: nil, retryable: false, context: context)
    end

    def self.failure(code:, message:, retryable: false, context: {})
      raise ArgumentError, "failure cannot use code :ok" if code == :ok

      new(success: false, code: code, message: message, retryable: retryable, context: context)
    end

    # `true` is the only success. An exact AdapterResult is rebuilt through new
    # from its stored fields. Subclasses and impostors are failures. Only the
    # real class name is kept.
    def self.from_write(value, operation:)
      return rebuild(value, operation: operation) if real_class(value).equal?(self)

      context = { operation: operation }
      return success(context: context) if true.equal?(value)
      return rejected_write(context) if false.equal?(value)
      return unanswered_write(context) if nil.equal?(value)

      unexpected_write(value, operation)
    end

    def self.from_exception(error, operation:)
      failure(
        code: :exception,
        message: Corvid.sanitize_phi(error.message),
        retryable: transient_network_error?(error),
        context: { operation: operation, error_class: real_class_name(error) }
      )
    end

    def success? = true.equal?(success)

    def failure? = !success?

    def retryable? = retryable == true

    # Flat hash for a log line. Context entries named success, code, message,
    # or retryable are dropped, then the base fields are merged. A non-nil
    # message is passed through the PHI sanitizer.
    def to_log_h
      base = {
        success: success,
        code: code,
        message: nil.equal?(message) ? nil : Corvid.sanitize_phi(message),
        retryable: retryable
      }
      kept = context.reject { |key, _value| %w[success code message retryable].include?(key.to_s) }
      kept.merge(base)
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
        context: { operation: operation, returned_class: real_class_name(value) }
      )
    end

    # `to_h` reads stored members without dispatching to the instance. Nil
    # fields from an uninitialised instance fail closed in new.
    def self.rebuild(value, operation:)
      stored = instance_method(:to_h).bind_call(value)
      new(
        success: stored[:success],
        code: stored[:code],
        message: sanitized_message(stored[:message]),
        retryable: stored[:retryable],
        context: sanitized_context(stored[:context], operation)
      )
    end

    def self.sanitized_message(message)
      return nil if nil.equal?(message)

      Corvid.sanitize_phi(message)
    end

    def self.sanitized_context(context, operation)
      return context unless context.is_a?(Hash)

      sanitized = context.to_h { |key, entry|
        [ key, entry.is_a?(String) ? Corvid.sanitize_phi(entry) : entry ]
      }
      sanitized.merge(operation: operation)
    end

    # `bind_call` reads the class without sending `class` to the value, so a
    # BasicObject or an impostor cannot hide its real class.
    def self.real_class(value)
      Kernel.instance_method(:class).bind_call(value)
    end

    def self.real_class_name(value)
      Module.instance_method(:name).bind_call(real_class(value))
    end

    def self.transient_network_error?(error)
      self::TRANSIENT_NETWORK_ERRORS.any? { |klass| error.is_a?(klass) }
    end
    private_class_method :rejected_write, :unanswered_write, :unexpected_write,
      :rebuild, :sanitized_message, :sanitized_context,
      :real_class, :real_class_name, :transient_network_error?
  end
end
