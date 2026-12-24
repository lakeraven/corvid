# frozen_string_literal: true

module Corvid
  # Maps a patient's tribal affiliation between Corvid's internal record
  # and the FHIR Patient extensions (#438):
  #
  # - one US Core Tribal Affiliation extension (EXTENSION_URL) per tribe,
  #   with a tribalAffiliation CodeableConcept holding exactly one coding
  #   and an optional isEnrolled boolean;
  # - at most one IHS community extension (COMMUNITY_EXTENSION_URL) with
  #   a valueCoding.
  #
  # Export (to_extensions, apply) and import (from_patient) are inverse:
  # apply then from_patient returns an equal record. isEnrolled that was
  # never recorded stays nil both ways; it is never read as true or false.
  #
  # Import never guesses. An extension it cannot map exactly, including
  # one carrying content the record has no place for (any key beyond
  # those listed, of any key type), is left out of the record and
  # reported as an Issue holding a deeply frozen copy of the raw
  # extension. A defective extension is never half-mapped. Entries with
  # any other url are ignored on import and kept in place by apply.
  #
  # apply refuses to overwrite extensions it cannot read: when the
  # Patient holds a tribal affiliation or community extension that
  # from_patient reports as an Issue, apply raises UnmappedExtensionsError
  # instead of replacing it, so unread content is never silently dropped.
  #
  # The US Core extension carries only tribalAffiliation and isEnrolled,
  # so the community of residence travels in Corvid's own Patient
  # extension.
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
  # trivially clean, including one whose extensions all failed to import.
  # Callers must also check Import#issues.
  #
  # Nothing here persists: every function takes and returns values.
  module UsCoreTribalAffiliation
    EXTENSION_URL = "http://hl7.org/fhir/us/core/StructureDefinition/us-core-tribal-affiliation"
    COMMUNITY_EXTENSION_URL = "https://lakeraven.com/fhir/StructureDefinition/ihs-community"

    TRIBAL_AFFILIATION = "tribalAffiliation"
    IS_ENROLLED = "isEnrolled"
    private_constant :TRIBAL_AFFILIATION, :IS_ENROLLED

    CODING_KEYS = %w[system code display].freeze
    EXTENSION_KEYS = %w[url extension].freeze
    TRIBE_SUB_KEYS = %w[url valueCodeableConcept].freeze
    ENROLLED_SUB_KEYS = %w[url valueBoolean].freeze
    COMMUNITY_KEYS = %w[url valueCoding].freeze
    CONCEPT_KEYS = %w[coding].freeze
    private_constant :CODING_KEYS, :EXTENSION_KEYS, :TRIBE_SUB_KEYS, :ENROLLED_SUB_KEYS,
                     :COMMUNITY_KEYS, :CONCEPT_KEYS

    ISSUE_KINDS = %i[
      missing_tribal_affiliation
      invalid_tribal_affiliation
      invalid_is_enrolled
      unexpected_sub_extension
      invalid_community
      duplicate_community
    ].freeze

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

    # An extension import could not map. kind is one of ISSUE_KINDS, url
    # the extension's url, raw a deeply frozen copy of the extension as
    # found (every nested Hash, Array and String is frozen).
    Issue = Data.define(:kind, :url, :raw)

    # Raised by apply when the Patient holds tribal affiliation or
    # community extensions that from_patient could not map. issues is the
    # frozen Array of those Issues. The message names only counts and
    # kinds, never a code, display, url or other extension content.
    class UnmappedExtensionsError < StandardError
      attr_reader :issues

      def initialize(issues)
        @issues = issues.dup.freeze
        counts = @issues.map(&:kind).tally.map { |kind, n| "#{kind}: #{n}" }.join(", ")
        super("Patient has #{@issues.size} tribal affiliation or community extension(s) " \
              "that could not be mapped (#{counts}); apply will not overwrite them")
      end
    end

    # The result of from_patient: the record of everything that mapped
    # exactly, and an Issue for each extension that did not.
    Import = Data.define(:record, :issues) do
      def clean?
        issues.empty?
      end
    end

    # A code reconcile could not confirm as active. field is :tribe (index
    # is the affiliation's position) or :community (index nil). status is
    # :deprecated, :unknown, :wrong_system, or :unverifiable when no code
    # set was supplied (code_set_version is then nil).
    Flag = Data.define(:field, :index, :coding, :status, :code_set_version)

    # The record reconcile was given, unchanged, and its flags. clean?
    # means no code on the record was flagged; it does not mean the
    # affiliation is verified. An empty record is trivially clean, so
    # callers must also check Import#issues.
    Reconciliation = Data.define(:record, :flags) do
      def clean?
        flags.empty?
      end
    end

    class << self
      # The Patient extensions for record: one US Core extension per
      # affiliation, in order, then the community extension when present.
      def to_extensions(record)
        require_record!(record)

        exts = record.affiliations.map { |aff| affiliation_extension(aff) }
        exts << { "url" => COMMUNITY_EXTENSION_URL, "valueCoding" => coding_hash(record.community) } if record.community
        exts
      end

      # A copy of patient with its tribal affiliation and community
      # extensions replaced by those for record. Every other extension
      # entry keeps its place; the new extensions follow them. The input is
      # not changed. An empty result removes the extension key.
      #
      # Raises UnmappedExtensionsError, leaving patient unchanged, when
      # from_patient reports any Issue for patient: apply never overwrites
      # an owned extension it could not read.
      def apply(patient, record)
        require_patient!(patient)
        require_record!(record)

        existing = from_patient(patient)
        raise UnmappedExtensionsError, existing.issues if existing.issues.any?

        result = patient.deep_dup
        kept = Array(result["extension"]).reject { |ext| ext.is_a?(Hash) && owned_url?(ext["url"]) }
        extensions = kept + to_extensions(record)
        if extensions.empty?
          result.delete("extension")
        else
          result["extension"] = extensions
        end
        result
      end

      # The record carried by patient's extensions, and an Issue for each
      # tribal affiliation or community extension that could not be mapped
      # exactly.
      def from_patient(patient)
        require_patient!(patient)

        extensions = patient.fetch("extension", [])
        affiliations = []
        issues = []
        community_exts = []

        extensions.each do |ext|
          next unless ext.is_a?(Hash)

          case ext["url"]
          when EXTENSION_URL
            parsed = parse_affiliation(ext)
            parsed.is_a?(Affiliation) ? affiliations << parsed : issues << issue(parsed, ext)
          when COMMUNITY_EXTENSION_URL
            community_exts << ext
          end
        end

        community = nil
        if community_exts.size > 1
          community_exts.each { |ext| issues << issue(:duplicate_community, ext) }
        elsif community_exts.size == 1
          ext = community_exts.first
          community = parse_community(ext)
          issues << issue(:invalid_community, ext) unless community
        end

        Import.new(
          record: Record.new(affiliations: affiliations, community: community),
          issues: issues.freeze
        )
      end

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

      def require_patient!(patient)
        unless patient.is_a?(Hash) && patient["resourceType"] == "Patient"
          raise ArgumentError, "patient must be a FHIR Patient Hash"
        end
        return if !patient.key?("extension") || patient["extension"].is_a?(Array)

        raise ArgumentError, "Patient extension must be an Array"
      end

      def require_record!(record)
        raise ArgumentError, "record must be a #{Record}" unless record.is_a?(Record)
      end

      def require_code_set!(code_set, name)
        return if code_set.nil? || code_set.is_a?(TribalAffiliationCodeSet)

        raise ArgumentError, "#{name} must be a Corvid::TribalAffiliationCodeSet or nil"
      end

      def owned_url?(url)
        url == EXTENSION_URL || url == COMMUNITY_EXTENSION_URL
      end

      def issue(kind, ext)
        Issue.new(kind: kind, url: deep_frozen_copy(ext["url"]), raw: deep_frozen_copy(ext))
      end

      def deep_frozen_copy(value)
        case value
        when Hash
          value.each_with_object({}) { |(k, v), copy| copy[deep_frozen_copy(k)] = deep_frozen_copy(v) }.freeze
        when Array
          value.map { |v| deep_frozen_copy(v) }.freeze
        else
          value.dup.freeze
        end
      end

      # True when hash has exactly the keys in expected. Keys of any type
      # are compared without sorting, so a mixed-key Hash is simply false.
      def exact_keys?(hash, expected)
        hash.size == expected.size && (hash.keys - expected).empty?
      end

      def check(field, index, coding, code_set)
        if code_set.nil?
          return Flag.new(field: field, index: index, coding: coding, status: :unverifiable, code_set_version: nil)
        end

        status = code_set.status(coding)
        return nil if status == :active

        Flag.new(field: field, index: index, coding: coding, status: status, code_set_version: code_set.version)
      end

      def affiliation_extension(aff)
        subs = [
          { "url" => TRIBAL_AFFILIATION, "valueCodeableConcept" => { "coding" => [ coding_hash(aff.tribe) ] } }
        ]
        subs << { "url" => IS_ENROLLED, "valueBoolean" => aff.enrolled } unless aff.enrolled.nil?
        { "url" => EXTENSION_URL, "extension" => subs }
      end

      def coding_hash(coding)
        hash = { "system" => coding.system, "code" => coding.code }
        hash["display"] = coding.display unless coding.display.nil?
        hash
      end

      # An Affiliation, or the issue kind that stops the extension mapping.
      # One kind is reported per extension. When an extension has several
      # defects, the first that applies in this order wins:
      #   1. any top-level key, of any type, other than url and extension
      #      (value[x], id, modifierExtension, a Symbol key, ...)
      #                                          -> :unexpected_sub_extension
      #   2. extension missing, not an Array, or empty
      #                                          -> :missing_tribal_affiliation
      #   3. any sub-extension entry that is not a Hash (nil included), or
      #      whose url is neither tribalAffiliation nor isEnrolled
      #                                          -> :unexpected_sub_extension
      #   4. no tribalAffiliation                -> :missing_tribal_affiliation
      #   5. more than one tribalAffiliation, or one that is not a
      #      CodeableConcept with exactly one valid coding
      #                                          -> :invalid_tribal_affiliation
      #   6. more than one isEnrolled, or one that is not exactly
      #      valueBoolean true or false          -> :invalid_is_enrolled
      def parse_affiliation(ext)
        return :unexpected_sub_extension unless (ext.keys - EXTENSION_KEYS).empty?

        subs = ext["extension"]
        return :missing_tribal_affiliation unless subs.is_a?(Array) && !subs.empty?

        unless subs.all? { |sub| sub.is_a?(Hash) && [ TRIBAL_AFFILIATION, IS_ENROLLED ].include?(sub["url"]) }
          return :unexpected_sub_extension
        end

        tribal = subs.select { |sub| sub["url"] == TRIBAL_AFFILIATION }
        enrolled = subs.select { |sub| sub["url"] == IS_ENROLLED }
        return :missing_tribal_affiliation if tribal.empty?
        return :invalid_tribal_affiliation if tribal.size > 1

        tribe = parse_tribe(tribal.first)
        return :invalid_tribal_affiliation unless tribe
        return :invalid_is_enrolled if enrolled.size > 1

        enrolled_value = nil
        if enrolled.size == 1
          sub = enrolled.first
          return :invalid_is_enrolled unless exact_keys?(sub, ENROLLED_SUB_KEYS)

          enrolled_value = sub["valueBoolean"]
          return :invalid_is_enrolled unless enrolled_value.equal?(true) || enrolled_value.equal?(false)
        end

        Affiliation.new(tribe: tribe, enrolled: enrolled_value)
      end

      # The tribe Coding, or nil when the sub-extension holds anything but
      # a CodeableConcept with exactly one mappable coding.
      def parse_tribe(sub)
        return nil unless exact_keys?(sub, TRIBE_SUB_KEYS)

        concept = sub["valueCodeableConcept"]
        return nil unless concept.is_a?(Hash) && exact_keys?(concept, CONCEPT_KEYS)

        codings = concept["coding"]
        return nil unless codings.is_a?(Array) && codings.size == 1

        build_coding(codings.first)
      end

      def parse_community(ext)
        return nil unless exact_keys?(ext, COMMUNITY_KEYS)

        build_coding(ext["valueCoding"])
      end

      # A Coding from a FHIR coding hash, or nil when the hash has keys the
      # Coding cannot hold or values it refuses.
      def build_coding(hash)
        return nil unless hash.is_a?(Hash) && (hash.keys - CODING_KEYS).empty?
        # display may be absent; when present it must be a String, not null.
        return nil if hash.key?("display") && !hash["display"].is_a?(String)

        Coding.new(system: hash["system"], code: hash["code"], display: hash["display"])
      rescue ArgumentError
        nil
      end
    end
  end
end
