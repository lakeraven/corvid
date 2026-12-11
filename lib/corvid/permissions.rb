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
  # allows the action (+Decision#permitted?+ is true only then). +:denied+
  # means the host answered +false+. +:undetermined+ means the check did not
  # produce a boolean answer: the capability is unknown, there is no user,
  # the user does not implement the interface, the check raised, the host
  # returned +nil+, or the host returned something other than +true+ or
  # +false+. Undetermined is not permission.
  #
  # A Decision records the capability, the outcome, and a reason symbol. It
  # holds no user object.
  module Permissions
    CAPABILITIES = %i[approve_referral check_eligibility read_eligibility_decisions].freeze

    Decision = Data.define(:capability, :outcome, :reason) do
      def permitted?
        outcome == :permitted
      end
    end

    class << self
      def decide(user, capability)
        refusal = refusal_decision(user, capability)
        return refusal if refusal

        status, answer = host_answer(user, capability)
        return undetermined(capability, :check_failed) if :check_failed.equal?(status)

        classify(capability, answer)
      end

      def permitted?(user, capability)
        decide(user, capability).permitted?
      end

      private

      def refusal_decision(user, capability)
        unless CAPABILITIES.include?(capability)
          return undetermined(capability, :unknown_capability)
        end
        return undetermined(capability, :no_user) if nil.equal?(user)
        unless user.respond_to?(:corvid_can?)
          return undetermined(capability, :interface_not_implemented)
        end

        nil
      end

      # The exception object is discarded. Its message is not a reason.
      def host_answer(user, capability)
        [ :answered, user.corvid_can?(capability) ]
      rescue StandardError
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
