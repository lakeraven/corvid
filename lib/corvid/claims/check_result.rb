# frozen_string_literal: true

module Corvid
  module Claims
    class CheckResult
      attr_reader :status, :reason_code, :missing

      def self.pass = new(status: :pass)

      def self.hold(reason_code)
        raise ArgumentError, "hold reason_code is blank" if reason_code.nil? || reason_code.to_s.strip.empty?

        new(status: :hold, reason_code: reason_code.to_s)
      end

      def self.could_not_determine(missing)
        raise ArgumentError, "could_not_determine missing is blank" if missing.nil? || missing.to_s.strip.empty?

        new(status: :could_not_determine, missing: missing.to_s)
      end

      def initialize(status:, reason_code: nil, missing: nil)
        @status = status
        @reason_code = reason_code
        @missing = missing
      end
      private_class_method :new

      def pass? = status == :pass
      def hold? = status == :hold
      def could_not_determine? = status == :could_not_determine
    end
  end
end
