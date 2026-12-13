# frozen_string_literal: true

module Corvid
  module Adapters
    # Raised by a port operation that an adapter does not implement. It is a
    # NotImplementedError, so every existing `rescue NotImplementedError`
    # still catches it. +port+ and +operation+ are Symbols.
    class UnsupportedOperation < NotImplementedError
      attr_reader :port, :operation

      def initialize(message = nil, port: nil, operation: nil)
        super(message)
        @port = port
        @operation = operation
      end
    end
  end
end
