# frozen_string_literal: true

module Corvid
  module Terminology
    # An expansion that cannot be completed. #reason is a symbol; the message
    # names that reason and the offending system, code, version, or filter.
    class ExpansionError < StandardError
      attr_reader :reason

      def initialize(reason, detail = nil)
        @reason = reason
        super(detail.nil? || detail == "" ? reason.to_s : "#{reason}: #{detail}")
      end
    end
  end
end
