# frozen_string_literal: true

module Corvid
  # Host authorization interface.
  #
  # A host user implements +corvid_can?(capability)+ and returns +true+
  # (granted), +false+ (not granted), or +nil+ (no answer). Corvid ships no
  # role-to-capability mapping; the host owns that mapping and decides which
  # of its roles or security keys grant each capability.
  #
  # #decide returns a Decision with one of three outcomes. Only +:permitted+
  # allows the action (+Decision#permitted?+ is true only when the outcome is
  # that symbol). +:denied+ means the host answered +false+. +:undetermined+
  # means the check did not produce a boolean answer: the capability is
  # unknown, there is no user, the user does not implement the interface,
  # asking the user failed, the host returned +nil+, or the host returned
  # something other than +true+ or +false+. Undetermined is not permission.
  #
  # Checks run in order: unknown capability, nil user, then the interface
  # probe and the host answer. Only those last two touch the user, and both
  # sit in one rescue. +StandardError+ and +ScriptError+ become
  # +:check_failed+ and the exception is discarded. +ScriptError+ covers
  # +NotImplementedError+, +LoadError+, and +SyntaxError+. +Interrupt+,
  # +SignalException+, +NoMemoryError+, +SystemExit+, +SystemStackError+,
  # +SecurityError+, and a bare +Exception+ propagate unchanged, with their
  # message. A host should not raise those from +corvid_can?+.
  #
  # A Decision records the capability (nil when it is unknown), the outcome,
  # and a reason symbol. It holds no user object and no exception.
  module Permissions
    CAPABILITIES = %i[approve_referral check_eligibility read_eligibility_decisions].freeze

    Decision = Data.define(:capability, :outcome, :reason) do
      def permitted?
        :permitted.equal?(outcome)
      end
    end

    class << self
      def decide(user, capability)
        return undetermined(nil, :unknown_capability) unless CAPABILITIES.include?(capability)
        return undetermined(capability, :no_user) if nil.equal?(user)

        status, answer = host_answer(user, capability)
        return undetermined(capability, status) unless :answered.equal?(status)

        classify(capability, answer)
      end

      def permitted?(user, capability)
        decide(user, capability).permitted?
      end

      private

      # Every message to the user shares this rescue. The exception object
      # is discarded. ScriptError covers NotImplementedError, LoadError,
      # and SyntaxError. Interrupt, SignalException, NoMemoryError,
      # SystemExit, SystemStackError, SecurityError, and a bare Exception
      # propagate unchanged, with their message.
      def host_answer(user, capability)
        unless user.respond_to?(:corvid_can?)
          return [ :interface_not_implemented, nil ]
        end

        [ :answered, user.corvid_can?(capability) ]
      rescue StandardError, ScriptError
        [ :check_failed, nil ]
      end

      def classify(capability, answer)
        return granted(capability) if true.equal?(answer)
        return denied(capability) if false.equal?(answer)
        return undetermined(capability, :no_answer) if nil.equal?(answer)

        undetermined(capability, :non_boolean_answer)
      end

      def granted(capability)
        Decision.new(capability: capability, outcome: :permitted, reason: :granted)
      end

      def denied(capability)
        Decision.new(capability: capability, outcome: :denied, reason: :not_granted)
      end

      def undetermined(capability, reason)
        Decision.new(capability: capability, outcome: :undetermined, reason: reason)
      end
    end
  end
end

require "corvid/permissions/vista_user"
