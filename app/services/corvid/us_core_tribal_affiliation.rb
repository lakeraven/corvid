# frozen_string_literal: true

module Corvid
  # A patient's tribal affiliation as Corvid holds it, and the check of its
  # codes against code-set versions (#438).
  #
  # A Record lists the tribes the patient is affiliated with, each as an
  # Affiliation with an enrolled flag, and the community of residence.
  # isEnrolled that was never recorded is nil; it is never read as true or
  # false.
  #
  # reconcile checks the codes against TribalAffiliationCodeSet versions
  # and reports each code that is not active as a Flag. It never changes
  # or drops a code. With no code set for a field, each coding in that
  # field is flagged :unverifiable: no code set means the code could not
  # be checked, not that it is valid. Code sets are passed in by the
  # caller; loading them from ValueSets is #437.
  #
  # Reconciliation#clean? means no code on the record was flagged, not
  # that the patient's affiliation is verified: an empty record is
  # trivially clean.
  #
  # Nothing here persists: every function takes and returns values.
  module UsCoreTribalAffiliation
    # A code from a tribe or community code system. system and code are
    # non-blank Strings, display is nil or a String. Values are kept
    # exactly as given (frozen copies, never stripped or case-folded).
    Coding = Data.define(:system, :code, :display) do
      def initialize(system:, code:, display: nil)
        raise ArgumentError, "system must be a non-blank String" unless non_blank?(system)
        raise ArgumentError, "code must be a non-blank String" unless non_blank?(code)
        raise ArgumentError, "display must be nil or a String" unless display.nil? || display.is_a?(String)

        super(system: system.dup.freeze, code: code.dup.freeze, display: display&.dup&.freeze)
      end

      private

      def non_blank?(value)
        value.is_a?(String) && !value.strip.empty?
      end
    end

    # One tribe the patient is affiliated with. enrolled is true, false,
    # or nil when enrollment was not recorded.
    Affiliation = Data.define(:tribe, :enrolled) do
      def initialize(tribe:, enrolled:)
        raise ArgumentError, "tribe must be a Coding" unless tribe.is_a?(Coding)
        unless enrolled.nil? || enrolled.equal?(true) || enrolled.equal?(false)
          raise ArgumentError, "enrolled must be true, false or nil"
        end

        super
      end
    end

    # A patient's tribal affiliations, in order, and community (nil when
    # none). affiliations may be empty.
    Record = Data.define(:affiliations, :community) do
      def initialize(affiliations:, community:)
        raise ArgumentError, "affiliations must be an Array" unless affiliations.is_a?(Array)
        unless affiliations.all? { |a| a.is_a?(Affiliation) }
          raise ArgumentError, "each affiliation must be an Affiliation"
        end
        raise ArgumentError, "community must be a Coding or nil" unless community.nil? || community.is_a?(Coding)

        super(affiliations: affiliations.dup.freeze, community: community)
      end
    end

    # A code reconcile could not confirm as active. field is :tribe (index
    # is the affiliation's position) or :community (index nil). status is
    # :deprecated, :unknown, :wrong_system, or :unverifiable when no code
    # set was supplied (code_set_version is then nil).
    Flag = Data.define(:field, :index, :coding, :status, :code_set_version)

    # The record reconcile was given, unchanged, and its flags. clean?
    # means no code on the record was flagged; it does not mean the
    # affiliation is verified. An empty record is trivially clean.
    Reconciliation = Data.define(:record, :flags) do
      def clean?
        flags.empty?
      end
    end

    class << self
      # Checks each tribe code against tribe_code_set and the community
      # code against community_code_set. Both keywords are required; nil
      # means no code set is available, and the codes are flagged
      # :unverifiable rather than passed.
      def reconcile(record, tribe_code_set:, community_code_set:)
        require_record!(record)
        require_code_set!(tribe_code_set, "tribe_code_set")
        require_code_set!(community_code_set, "community_code_set")

        flags = []
        record.affiliations.each_with_index do |aff, index|
          flag = check(:tribe, index, aff.tribe, tribe_code_set)
          flags << flag if flag
        end
        if record.community
          flag = check(:community, nil, record.community, community_code_set)
          flags << flag if flag
        end

        Reconciliation.new(record: record, flags: flags.freeze)
      end

      private

      def require_record!(record)
        raise ArgumentError, "record must be a #{Record}" unless record.is_a?(Record)
      end

      def require_code_set!(code_set, name)
        return if code_set.nil? || code_set.is_a?(TribalAffiliationCodeSet)

        raise ArgumentError, "#{name} must be a Corvid::TribalAffiliationCodeSet or nil"
      end

      def check(field, index, coding, code_set)
        if code_set.nil?
          return Flag.new(field: field, index: index, coding: coding, status: :unverifiable, code_set_version: nil)
        end

        status = code_set.status(coding)
        return nil if status == :active

        Flag.new(field: field, index: index, coding: coding, status: status, code_set_version: code_set.version)
      end
    end
  end
end
