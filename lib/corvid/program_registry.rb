# frozen_string_literal: true

module Corvid
  # Registry of programs Corvid can manage. Programs are identified by a
  # string code; each program declares an optional milestone ladder used by
  # ProgramTemplateService when materializing a case, and an optional
  # vocabulary of life-outcome codes a Corvid::CaseOutcome may carry
  # (corvid#332).
  #
  # Built-in entries cover the IHS programs the engine ships with. Hosts can
  # register additional programs (CMMI models, state Medicaid initiatives,
  # commercial programs) from an initializer:
  #
  #   Corvid::ProgramRegistry.register(
  #     "access_bh",
  #     display_name: "ACCESS Behavioral Health",
  #     milestones: [
  #       { key: "initial_phq9", description: "Initial PHQ-9", days_after_anchor: 0, required: true },
  #       ...
  #     ],
  #     outcome_codes: %w[housed returned_to_homelessness lost_to_contact]
  #   )
  #
  # outcome_codes are lower snake_case (a letter, then letters, digits or
  # underscores, at most 64 characters), unique within the program, and
  # stored in order as frozen Strings. Built-in programs declare none, and
  # an unregistered program has none: no vocabulary permits no outcome.
  #
  # Replaces the previous fixed Case::PROGRAM_TYPES enum so non-IHS programs
  # can enroll without engine forks.
  module ProgramRegistry
    Entry = Struct.new(:code, :display_name, :milestones, :outcome_codes, keyword_init: true)

    DEFAULTS = [
      {
        code: "tb",
        display_name: "Tuberculosis",
        milestones: [
          { key: "initial_skin_test", description: "Initial TST/IGRA test", days_after_anchor: 0, required: true },
          { key: "chest_xray", description: "Chest X-ray", days_after_anchor: 7, required: true },
          { key: "treatment_start", description: "Start treatment", days_after_anchor: 14, required: true },
          { key: "followup_6mo", description: "6-month follow-up", days_after_anchor: 180, required: true }
        ]
      },
      {
        code: "hep_b",
        display_name: "Hepatitis B Perinatal",
        milestones: [
          { key: "hbig_administration", description: "HBIG administration within 12 hours", days_after_anchor: 0, required: true },
          { key: "hepb_dose_1", description: "Hep B vaccine dose 1", days_after_anchor: 0, required: true },
          { key: "hepb_dose_2", description: "Hep B vaccine dose 2", days_after_anchor: 30, required: true },
          { key: "hepb_dose_3", description: "Hep B vaccine dose 3", days_after_anchor: 180, required: true },
          { key: "post_vaccination_test", description: "Post-vaccination serology", days_after_anchor: 270, required: true }
        ]
      },
      {
        code: "immunization",
        display_name: "Routine Immunization",
        milestones: [
          { key: "review_record", description: "Review immunization record", days_after_anchor: 0, required: true },
          { key: "administer", description: "Administer vaccines", days_after_anchor: 1, required: true }
        ]
      },
      { code: "sti", display_name: "STI", milestones: [] },
      { code: "neonatal", display_name: "Neonatal", milestones: [] },
      { code: "lead", display_name: "Lead Exposure", milestones: [] },
      { code: "communicable_disease", display_name: "Communicable Disease", milestones: [] },
      # Community Health Representative (CHR) program templates (#105).
      # Generic outreach steps only; no clinical dosing.
      {
        code: "chr_diabetes_prevention",
        display_name: "CHR Diabetes Prevention",
        milestones: [
          { key: "enrollment_home_visit", description: "Enrollment home visit", days_after_anchor: 0, required: true },
          { key: "lifestyle_education_session", description: "Healthy lifestyle education session", days_after_anchor: 14, required: true },
          { key: "followup_home_visit_30d", description: "30-day follow-up home visit", days_after_anchor: 30, required: true },
          { key: "followup_home_visit_90d", description: "90-day follow-up home visit", days_after_anchor: 90, required: false },
          { key: "program_review_180d", description: "6-month program review", days_after_anchor: 180, required: true }
        ]
      },
      {
        code: "chr_elder_care",
        display_name: "CHR Elder Care",
        milestones: [
          { key: "enrollment_home_visit", description: "Enrollment home visit", days_after_anchor: 0, required: true },
          { key: "home_safety_check", description: "Home safety check", days_after_anchor: 7, required: true },
          { key: "followup_home_visit_30d", description: "30-day follow-up home visit", days_after_anchor: 30, required: true },
          { key: "caregiver_education_session", description: "Caregiver education session", days_after_anchor: 45, required: false },
          { key: "program_review_90d", description: "90-day program review", days_after_anchor: 90, required: true }
        ]
      },
      {
        code: "chr_maternal_health",
        display_name: "CHR Maternal Health",
        milestones: [
          { key: "enrollment_home_visit", description: "Enrollment home visit", days_after_anchor: 0, required: true },
          { key: "prenatal_education_session", description: "Prenatal education session", days_after_anchor: 14, required: true },
          { key: "followup_home_visit_30d", description: "30-day follow-up home visit", days_after_anchor: 30, required: true },
          { key: "appointment_reminder_check", description: "Check upcoming appointments are scheduled", days_after_anchor: 60, required: false },
          { key: "program_review_120d", description: "120-day program review", days_after_anchor: 120, required: true }
        ]
      }
    ].freeze

    # Codes of the built-in CHR program templates. Membership here does not
    # imply registration: callers must still confirm the code is registered.
    CHR_TEMPLATE_CODES = %w[chr_diabetes_prevention chr_elder_care chr_maternal_health].freeze

    REQUIRED_MILESTONE_FIELDS = %i[key description days_after_anchor].freeze

    # Lower snake_case, starting with a letter, 1 to 64 characters. \z, not
    # $, so a trailing newline is refused.
    OUTCOME_CODE_FORMAT = /\A[a-z][a-z0-9_]{0,63}\z/

    NO_OUTCOME_CODES = [].freeze

    class << self
      def register(code, display_name:, milestones: [], outcome_codes: [])
        ensure_loaded
        code = code.to_s
        @entries[code] = build_entry(code, display_name, milestones, outcome_codes)
      end

      def find(code)
        ensure_loaded
        @entries[code.to_s]
      end

      def codes
        ensure_loaded
        @entries.keys
      end

      def exists?(code)
        ensure_loaded
        @entries.key?(code.to_s)
      end

      # The frozen outcome vocabulary for a program. An unregistered program
      # (or nil) has none: an empty list, never "anything goes".
      def outcome_codes(code)
        entry = find(code)
        entry.nil? ? NO_OUTCOME_CODES : entry.outcome_codes
      end

      # Drop host registrations and reload defaults. Used by the engine boot
      # path and by tests that want a known-good baseline.
      def reset!
        @entries = nil
        @loaded = false
        ensure_loaded
      end

      # Drop everything, including defaults. Used by tests that need a truly
      # empty registry to verify a missing-program code path.
      def clear!
        @entries = {}
        @loaded = true
      end

      private

      def ensure_loaded
        return if @loaded

        @entries = {}
        DEFAULTS.each do |attrs|
          @entries[attrs[:code]] = build_entry(attrs[:code], attrs[:display_name], attrs[:milestones], [])
        end
        @loaded = true
      end

      # Everything is validated before the Entry is built, so a refused
      # registration leaves any existing entry for the code untouched.
      def build_entry(code, display_name, milestones, outcome_codes)
        Entry.new(
          code: code,
          display_name: display_name,
          milestones: milestones.map { |m| normalize_milestone(m) }.freeze,
          outcome_codes: normalize_outcome_codes(outcome_codes)
        )
      end

      # An Array of Strings or Symbols, each lower snake_case, no duplicates.
      # Anything else raises ArgumentError at registration so a host never
      # ships a vocabulary that silently permits or refuses the wrong codes.
      def normalize_outcome_codes(outcome_codes)
        unless outcome_codes.instance_of?(Array)
          raise ArgumentError, "outcome_codes must be an Array, got #{outcome_codes.class}"
        end

        codes = outcome_codes.map do |raw|
          unless raw.instance_of?(String) || raw.instance_of?(Symbol)
            raise ArgumentError, "outcome code must be a String or Symbol, got #{raw.class}"
          end

          value = raw.to_s
          unless OUTCOME_CODE_FORMAT.match?(value)
            raise ArgumentError, "outcome code #{value.inspect} must be lower snake_case, 1 to 64 characters"
          end

          value.dup.freeze
        end

        duplicates = codes.tally.select { |_, count| count > 1 }.keys
        raise ArgumentError, "duplicate outcome codes: #{duplicates.inspect}" unless duplicates.empty?

        codes.freeze
      end

      # Accept symbol- or string-keyed hashes (common when programs come from
      # YAML / JSON config). Validate required fields up-front so a host
      # gets a clear ArgumentError at registration rather than a confusing
      # nil-attribute error later when ProgramTemplateService creates tasks.
      def normalize_milestone(milestone)
        unless milestone.is_a?(Hash)
          raise ArgumentError, "milestone must be a Hash, got #{milestone.class}"
        end

        m = milestone.transform_keys(&:to_sym)

        REQUIRED_MILESTONE_FIELDS.each do |field|
          if !m.key?(field) || (m[field].is_a?(String) && m[field].empty?) || m[field].nil?
            raise ArgumentError, "milestone is missing required field :#{field} (got #{milestone.inspect})"
          end
        end

        unless m[:days_after_anchor].is_a?(Integer)
          raise ArgumentError, "milestone :days_after_anchor must be Integer, got #{m[:days_after_anchor].class} (#{milestone.inspect})"
        end

        required = m.fetch(:required, false)
        unless required == true || required == false
          raise ArgumentError, "milestone :required must be true or false, got #{required.inspect} (#{milestone.inspect})"
        end

        {
          key: m[:key].to_s,
          description: m[:description].to_s,
          days_after_anchor: m[:days_after_anchor],
          required: required
        }.freeze
      end
    end
  end
end
