# frozen_string_literal: true

require "bigdecimal"
require "date"
require "time"
require_relative "claim"
require_relative "npi"

module Corvid
  module Rcm
    # Why a charge was not built, or why the set is incomplete.
    # `reference` is a FHIR reference, or nil when the problem describes the
    # encounter as a whole. Problems carry no names and no narrative.
    ChargeProblem = Data.define(:code, :reference) do
      def initialize(code:, reference: nil)
        super
      end
    end

    # In-memory charges for one encounter. `lines` are ClaimLines, `diagnoses`
    # are Diagnoses in claim order, and `coverage` has no subscriber
    # demographics. `rendering_provider_npi` is set only when every built line
    # names that same Practitioner NPI.
    ChargeSet = Data.define(
      :encounter_reference,
      :lines,
      :diagnoses,
      :coverage,
      :problems,
      :rendering_provider_npi
    ) do
      def initialize(encounter_reference:, lines:, diagnoses:, coverage:, problems:,
                     rendering_provider_npi: nil)
        super(
          encounter_reference: encounter_reference,
          lines: lines.dup.freeze,
          diagnoses: diagnoses.dup.freeze,
          coverage: coverage,
          problems: problems.dup.freeze,
          rendering_provider_npi: rendering_provider_npi
        )
      end
    end

    # Builds claim lines from a finalized FHIR R4 encounter already in memory.
    # Inputs are resource hashes. Nothing is read from an adapter and nothing
    # is persisted.
    #
    # Every coded lookup follows one rule: within one CodeableConcept, every
    # coding in the required system counts (a bare {system, code} hash is one
    # coding). None is absent, one distinct code is that code, and two or
    # more distinct codes are ambiguous. The first coding never wins.
    #
    # Present in the wrong shape is never absent: an element FHIR defines as
    # an array (type, location, diagnosis, coding, reasonReference,
    # performer, payor, extension) that is present as anything else is
    # malformed and fails closed with a named problem. References are read
    # only as the relative "<type>/<id>"; an absolute URL is no reference.
    #
    # Only Encounter.status "finished" produces lines. An unknown,
    # ambiguous, or contradictory modality stops the build with
    # :encounter_modality_unknown. Class must come from v3-ActCode as one
    # coding; more than one coding does not resolve. Encounter.type states
    # audio-only with SNOMED CT 185317003 or PHONE in v3-ParticipationMode,
    # video with VIDEOCONF, and in person with PHYSICAL there; any other
    # participation mode is ambiguous, and the same codes in another system
    # do not count. A location is eligible when its status is absent,
    # "active", or "completed". Only the HL7 R4 location-physical-type codes
    # state a place: "ho" is home and any other R4 code is another place.
    # Any other code in that system makes the place unknown, and eligible
    # locations stating both home and another place contradict. Ambulatory
    # is in person, POS 11, and does not resolve with a type stating any
    # mode but PHYSICAL, a home location, or an ambiguous or unknown type or
    # place. Virtual must state exactly one of video and audio-only, and
    # must state home or other; anything else does not resolve. Nothing is
    # guessed from what the encounter leaves out.
    #
    # A line is emitted when the procedure
    # has an id, is completed, belongs to this encounter (its
    # encounter.reference is exactly Encounter/<id>), is the first copy
    # of its id, carries one charge-set code from CPT or HCPCS in
    # Procedure.code.coding, has a valid
    # serviced date, every diagnosis it uses resolves to a billable
    # ICD-10-CM condition, and has a positive finite price from the injected
    # price list. A BigDecimal is kept and a positive Integer is converted to
    # BigDecimal. nil, a Float, a String, zero, a negative, NaN, or Infinity
    # is :no_price and not a line. No CPT or HCPCS coding is
    # :procedure_code_missing (could not determine); a real code outside
    # the set is :code_not_in_charge_set (determined no). Two different CPT
    # or HCPCS codes on one procedure, or one whose code is not a String,
    # are :procedure_code_ambiguous and not a line. The same code
    # repeated is one code. A missing id is one :procedure_missing_id and
    # not a line. Anything short of a line is a ChargeProblem.
    #
    # Claim diagnoses are only the diagnoses a billed line points at.
    # Those on the encounter's diagnosis list come first, in rank order;
    # those only a reasonReference names follow, in the order billed lines
    # first use them. Pointers follow that numbering. A procedure that does
    # not bill adds none. Encounter diagnoses
    # are listed in positive-integer rank order. A missing rank sorts last;
    # any other rank is invalid and the encounter list is not a fallback.
    # The same positive rank on two diagnoses, or two or more diagnoses with
    # no rank at all, is :diagnosis_rank_ambiguous and not a fallback; one
    # unranked diagnosis alone is the principal. Procedure.reasonReference,
    # in that order, supplies
    # the line's diagnosis pointers, and only when every reference resolves.
    # A procedure that names its own reasons never falls back to the
    # encounter; a reasonReference that is not an array is
    # :diagnosis_unresolved. With no reasonReference the line points at the
    # principal (lowest rank) only, and only when every encounter diagnosis
    # resolves to a billable code. That principal is the only fallback
    # diagnosis added to the claim. A later diagnosis is never promoted. One
    # ICD-10-CM code is one diagnosis, and a line cannot point at more than
    # four. A condition with two distinct ICD-10-CM codes, or a Condition id
    # given twice, is :diagnosis_not_billable.
    # verificationStatus is billable when it is absent, or when every coding
    # is in condition-ver-status and the code is confirmed, provisional, or
    # differential. Any other code, or a coding from another system, is not
    # billable.
    #
    # The serviced date is the calendar date written on performedDateTime, or
    # on performedPeriod.start when performedDateTime is absent. The period
    # end is never the service date. A malformed date or dateTime is missing.
    # Hour 24 is missing: Time.iso8601 would roll it to the next midnight.
    # A present performedDateTime that does not parse does not fall through
    # to the period. Units stay 1; performedPeriod length is
    # documented_minutes, not units, and only when performedDateTime is
    # absent, both ends are full dateTimes with an offset that pass the
    # serviced-date checks, the end is after the start, and the span is at
    # most 1440 minutes (whole minutes, floored); otherwise it is nil.
    # Rendering provider is a Practitioner
    # NPI in the US NPI system that is ten digits and passes the NPI check
    # digit (Corvid::Rcm::Npi). A malformed value is no NPI on that line and
    # is not copied. An actor counts when its reference starts
    # with "Practitioner/", or when it has no reference and its type is
    # "Practitioner". A reference to another resource does not count, even
    # if the type says Practitioner. An identifier or display alone does not
    # count, and an identifier in another system is not an NPI. Every
    # Practitioner performer must resolve to a valid NPI, or the line's NPI
    # is unresolved. Two distinct Practitioner NPIs on one procedure, on one
    # actor or across actors, are ambiguous. Coverage is the
    # reference Coverage/<id> and the FHIR status, never the member
    # identifier. payor[0] supplies the payer identifier only when its
    # reference starts with "Organization/", or when it has no reference and
    # its type is "Organization". A Patient, RelatedPerson, or untyped payor
    # leaves the payer identifier nil, records
    # :coverage_payer_not_organization, and its identifier is not copied.
    # Audio-only uses modifier 93 unless the coverage names one distinct
    # valueCode of exactly two uppercase letters or digits. Blank or
    # whitespace is no override. Two distinct values, a valueCode that is
    # not a String, another value[x], or any other override is
    # :audio_only_modifier_invalid and yields no audio-only lines; that
    # text is not copied.
    #
    # The charge set carries codes, amounts, dates, NPIs, and references.
    # Names, birth dates, addresses, and narrative text are never copied
    # (ADR 0003). Prices stay BigDecimal (ADR 0004).
    class ChargeBuilder
      CPT_SYSTEM = "http://www.ama-assn.org/go/cpt"
      HCPCS_SYSTEM = "https://www.cms.gov/Medicare/Coding/HCPCSReleaseCodeSets"
      ICD10_CM_SYSTEM = "http://hl7.org/fhir/sid/icd-10-cm"
      NPI_SYSTEM = "http://hl7.org/fhir/sid/us-npi"
      ACT_CODE_SYSTEM = "http://terminology.hl7.org/CodeSystem/v3-ActCode"
      LOCATION_PHYSICAL_TYPE_SYSTEM = "http://terminology.hl7.org/CodeSystem/location-physical-type"
      SNOMED_SYSTEM = "http://snomed.info/sct"
      PARTICIPATION_MODE_SYSTEM = "http://terminology.hl7.org/CodeSystem/v3-ParticipationMode"
      CONDITION_VER_STATUS_SYSTEM = "http://terminology.hl7.org/CodeSystem/condition-ver-status"
      AUDIO_ONLY_MODIFIER_EXTENSION = "https://corvid.example/fhir/StructureDefinition/audio-only-modifier"
      # Exactly two uppercase letters or digits, such as "FQ" or "93".
      # Blank is no override. Anything else is not a modifier.
      AUDIO_ONLY_MODIFIER_FORMAT = /\A[A-Z0-9]{2}\z/
      # Confirmed, provisional, and differential may be billed. A missing
      # verificationStatus may too. When it is present, every coding must
      # be in condition-ver-status and use one of those codes. Any other
      # code, or a coding from another system, is not billable.
      BILLABLE_VERIFICATION = %w[confirmed provisional differential].freeze
      MAX_DIAGNOSIS_POINTERS = 4

      PROCEDURE_CODE_SYSTEMS = [ CPT_SYSTEM, HCPCS_SYSTEM ].freeze
      # Audio-only: SNOMED CT telephone encounter, or PHONE participation mode.
      TELEPHONE_ENCOUNTER_CODE = "185317003"
      PHONE_PARTICIPATION_MODE = "PHONE"
      # Video: VIDEOCONF participation mode.
      VIDEO_PARTICIPATION_MODE = "VIDEOCONF"
      # In person: PHYSICAL participation mode. Any other code in
      # v3-ParticipationMode states no modality this builder bills and makes
      # the modality unknown.
      PHYSICAL_PARTICIPATION_MODE = "PHYSICAL"
      HOME_PHYSICAL_TYPE = "ho"
      # The HL7 R4 location-physical-type codes. Any other code in that
      # system states no place, and the location's place is unknown.
      LOCATION_PHYSICAL_TYPE_CODES = %w[si bu wi wa lvl co ro bd ve ho ca rd area jdn].freeze
      # What FhirHash.coded returns for two or more distinct codes in the
      # required system. It never equals a code.
      AMBIGUOUS = :ambiguous
      # What FhirHash reads for an element present in the wrong shape, such
      # as a Hash or String where FHIR defines an array. It is never read as
      # absent, and it never equals a code or an array.
      MALFORMED = :malformed
      # The longest performedPeriod read as documented_minutes. A longer
      # span is no documented minutes.
      MAX_DOCUMENTED_MINUTES = 1440
      AMBULATORY_CLASS = "AMB"
      VIRTUAL_CLASS = "VR"
      FINISHED_STATUS = "finished"
      COMPLETED_STATUS = "completed"
      # No status, active, or completed makes a location eligible to state
      # where the patient was, at home or elsewhere. planned and every other
      # status cannot.
      ELIGIBLE_LOCATION_STATUSES = %w[active completed].freeze

      # First behavioral-health charge set. Any other code is
      # :code_not_in_charge_set and does not become a line.
      CHARGE_CODES = %w[
        90791 90792 90832 90834
        90837 90846 90847 90853
      ].freeze

      # Place of service and modifiers for each ClaimLine modality. Kept in
      # step with place_of_service_matches_encounter_modality in
      # data/scrub_rules.yml. Audio-only uses POS 10 when the encounter
      # states home and POS 02 when it states another place. Its modifier is
      # 93 unless Coverage#audio_only_modifier is exactly two uppercase
      # letters or digits. Blank or whitespace is no override. Any other
      # value is invalid and produces no audio-only line. Video uses
      # modifier 95, POS 10 at home (physical type ho on a location whose
      # status is absent, active, or completed) and POS 02 when the encounter
      # states another place. A virtual visit that states no place does not
      # resolve.
      MODALITY_BILLING = {
        in_person: { place_of_service: "11", modifiers: [].freeze }.freeze,
        telehealth_patient_home: { place_of_service: "10", modifiers: [ "95" ].freeze }.freeze,
        telehealth_other: { place_of_service: "02", modifiers: [ "95" ].freeze }.freeze,
        audio_only: {
          place_of_service: "02",
          home_place_of_service: "10",
          modifiers: [ "93" ].freeze
        }.freeze
      }.freeze

      # This charge set bills one unit per procedure. Session length is
      # documented_minutes, from performedPeriod, and is not a unit count.
      UNITS = 1
      CURRENCY = "USD"

      # Reads a FHIR hash. Missing keys and non-hash intermediates become nil.
      # Absent data is never defaulted here.
      class FhirHash
        DATE_ONLY = /\A\d{4}-\d{2}-\d{2}\z/
        DATE_TIME = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\z/

        def initialize(value)
          @hash = value.is_a?(Hash) ? value : {}
        end

        def dig(*keys)
          self.class.dig_at(@hash, *keys)
        end

        # A FHIR element whose cardinality is 0..*. Absent is [], an Array is
        # itself, and anything else present is MALFORMED: present in the
        # wrong shape is never read as absent.
        def list(*keys)
          self.class.list_value(dig(*keys))
        end

        def self.list_value(value)
          return [] if value.nil?

          value.is_a?(Array) ? value : MALFORMED
        end

        def string_at(*keys)
          value = dig(*keys)
          value.is_a?(String) && !value.empty? ? value : nil
        end

        def reference(type)
          id = string_at("id")
          id.nil? ? nil : "#{type}/#{id}"
        end

        def self.dig_at(value, *keys)
          return nil unless value.is_a?(Hash)

          value.dig(*keys)
        rescue TypeError
          nil
        end

        # The one coded-lookup rule. Every coding of one CodeableConcept in
        # `system` counts; a bare {system, code} hash is one coding. nil when
        # there is none, the code when there is one distinct code, and
        # AMBIGUOUS when there are two or more, or when `coding` is present
        # but not an array. The first never wins.
        def self.coded(node, system)
          return AMBIGUOUS if node.is_a?(Hash) && list_value(node["coding"]) == MALFORMED

          found = codes_in(node, system)
          return nil if found.empty?

          found.length == 1 ? found.first : AMBIGUOUS
        end

        def self.codes_in(node, system)
          concept_codings(node).filter_map do |coding|
            coding["code"] if matching_code?(coding, system)
          end.uniq
        end
        private_class_method :codes_in

        def self.concept_codings(node)
          return [] unless node.is_a?(Hash)

          listed = node["coding"]
          listed = listed.is_a?(Array) ? listed.select { |coding| coding.is_a?(Hash) } : []
          [ node ] + listed
        end
        private_class_method :concept_codings

        # Distinct CPT and HCPCS codes on Procedure.code.coding. A coding in
        # one of those systems whose code is not a non-empty String counts as
        # MALFORMED, a value distinct from every code, and a `coding` that is
        # present but not an array is [MALFORMED].
        def self.procedure_codes(code)
          codings = list_value(dig_at(code, "coding"))
          return [ MALFORMED ] if codings == MALFORMED

          codings.filter_map { |coding| charge_system_code(coding) }.uniq
        end

        def self.charge_system_code(coding)
          return nil unless coding.is_a?(Hash)
          return nil unless PROCEDURE_CODE_SYSTEMS.include?(coding["system"])

          matching_code_text?(coding["code"]) ? coding["code"] : MALFORMED
        end
        private_class_method :charge_system_code

        # The id of a relative reference written exactly "<type>/<id>". An
        # absolute URL, a versioned reference, or another type is no id: a
        # resource on another server is not the one held in memory.
        def self.reference_id(reference, type)
          return nil unless reference.is_a?(String)

          marker = "#{type}/"
          return nil unless reference.start_with?(marker)

          id = reference.delete_prefix(marker)
          return nil if id.empty? || id.include?("/")

          id
        end

        def self.identifier_value(identifier)
          identifier_items(identifier).each do |item|
            value = item["value"]
            return value if value.is_a?(String) && !value.empty?
          end
          nil
        end

        # Only the HL7 US NPI system counts. A staff id on the same
        # Practitioner is not an NPI, whichever identifier comes first. Every
        # value in that system counts: each must be ten digits with a valid
        # check digit, or there is no NPI and nothing is copied. One distinct
        # value is the NPI; two distinct valid values are AMBIGUOUS.
        def self.npi(identifier)
          values = npi_values(identifier)
          return nil if values.empty? || !values.all? { |value| Npi.valid?(value) }

          distinct = values.uniq
          distinct.length == 1 ? distinct.first : AMBIGUOUS
        end

        def self.npi_values(identifier)
          identifier_items(identifier).filter_map do |item|
            value = item["value"]
            next unless item["system"] == NPI_SYSTEM
            next if value.nil? || value == ""

            value
          end
        end
        private_class_method :npi_values

        # Calendar date as written on a FHIR date or dateTime. The offset is
        # not applied, so a late evening in a negative offset stays that date.
        # A dateTime whose time or offset is malformed is not a date. Hour 24
        # is not a date: Time.iso8601 would roll it to the next midnight.
        def self.written_date(value)
          return nil unless acceptable_date?(value)

          Date.iso8601(value[0, 10])
        rescue ArgumentError
          nil
        end

        # Whole minutes from start to end, floored. Both must be full
        # dateTimes with an offset or Z that pass the serviced-date checks
        # (no hour 24, no zone-less time, no malformed offset), the end must
        # be after the start, and the span at most MAX_DOCUMENTED_MINUTES.
        # Anything else is nil.
        def self.minutes_between(start_value, end_value)
          return nil unless date_time?(start_value) && date_time?(end_value)

          elapsed = parsed_time(end_value) - parsed_time(start_value)
          return nil unless elapsed.positive? && elapsed <= MAX_DOCUMENTED_MINUTES * 60

          (elapsed / 60).floor
        end

        # Distinct non-blank valueCode texts of every extension with `url`,
        # stripped. MALFORMED when `extension` is not an array, or when such
        # an extension carries a non-String valueCode or any other value[x].
        # An extension with no value, or a blank valueCode, states nothing.
        def extension_codes(url)
          extensions = list("extension")
          return MALFORMED if extensions == MALFORMED

          values = extensions.filter_map { |extension| extension_value(extension, url) }
          return MALFORMED if values.include?(MALFORMED)

          values.reject(&:empty?).uniq
        end

        def extension_value(extension, url)
          return nil unless extension.is_a?(Hash) && extension["url"] == url
          return MALFORMED if extension.keys.any? { |key| other_value_key?(key) }

          text = extension["valueCode"]
          return nil if text.nil?

          text.is_a?(String) ? text.strip : MALFORMED
        end

        def other_value_key?(key)
          key.is_a?(String) && key.start_with?("value") && key != "valueCode"
        end

        def self.identifier_items(identifier)
          case identifier
          when Hash then [ identifier ]
          when Array then identifier.select { |item| item.is_a?(Hash) }
          else []
          end
        end
        private_class_method :identifier_items

        def self.matching_code?(node, system)
          node["system"] == system && matching_code_text?(node["code"])
        end
        private_class_method :matching_code?

        def self.matching_code_text?(code)
          code.is_a?(String) && !code.empty?
        end
        private_class_method :matching_code_text?

        def self.acceptable_date?(value)
          return false unless value.is_a?(String)
          return date_time?(value) if value.include?("T")

          DATE_ONLY.match?(value)
        end
        private_class_method :acceptable_date?

        def self.date_time?(value)
          return false unless value.is_a?(String) && DATE_TIME.match?(value)
          return false unless valid_clock_hour?(value)

          !parsed_time(value).nil?
        end
        private_class_method :date_time?

        # Hour 24 matches the shape regex and Time.iso8601 rolls it forward.
        # The hour written on the resource has to be 00 through 23.
        def self.valid_clock_hour?(value)
          value[11, 2].to_i < 24
        end
        private_class_method :valid_clock_hour?

        def self.parsed_time(value)
          return nil unless value.is_a?(String)

          Time.iso8601(value)
        rescue ArgumentError
          nil
        end
        private_class_method :parsed_time
      end

      # Claim diagnosis list. A code is on the claim only when a billed line
      # points at it. Codes on the encounter's diagnosis list come first, in
      # rank order; codes only a reasonReference names follow, in the order
      # billed lines first use them. Resolving a reference records a problem
      # when it cannot be billed. One ICD-10-CM code is one Diagnosis. Two
      # Conditions with the same id make that id not billable. The encounter
      # list is a fallback only when every entry resolves to a billable code.
      # The fallback line points at the principal only, and only that code is
      # added. A later diagnosis is never promoted to principal.
      class DiagnosisList
        def initialize(conditions)
          @duplicate_ids = {}
          @conditions = index_conditions(conditions)
          @items = []
          @resolved = {}
          @blocked = {}
          @used = []
          @problems = []
          @encounter_refs = []
          @fallback_blocked = false
          @fallback_prepared = false
          @fallback_codes = nil
        end

        attr_reader :items, :problems

        def block_fallback
          @fallback_blocked = true
        end

        def use_encounter(references)
          @encounter_refs = references
        end

        # Unique ICD-10-CM codes in reference order, or nil when any reference
        # cannot be billed. Does not add claim diagnoses.
        def codes_for(references)
          codes = references.map { |reference| code_for(reference) }
          return nil if codes.empty? || codes.any?(&:nil?)

          codes.uniq
        end

        # Encounter diagnosis codes in rank order when every one bills.
        # Nil when the list is empty, blocked, or any entry cannot be billed.
        # The caller adds only the principal to the claim.
        def fallback_codes
          prepare_fallback
          @fallback_codes
        end

        # Record the codes a billed line points at and return them in the
        # line's pointer order. A fallback line points at the principal only,
        # so the other encounter diagnoses are not added to the claim.
        def commit(codes, principal_only:)
          pointed_at = principal_only ? codes.take(1) : codes
          pointed_at.each { |code| @used << code unless @used.include?(code) }
          pointed_at
        end

        # Number the claim diagnoses once every line is known and return
        # code => sequence. Encounter codes come first in rank order, then
        # reason-only codes in first-use order.
        def number
          ordered = (encounter_order & @used) | @used
          @items = ordered.each_with_index.map do |code, index|
            Diagnosis.new(sequence: index + 1, code: code)
          end
          ordered.each_with_index.to_h { |code, index| [ code, index + 1 ] }
        end

        private

        # Billable codes of the encounter's ranked list. Read without
        # recording problems: it only orders codes a billed line already uses.
        def encounter_order
          @encounter_refs.filter_map do |reference|
            id = FhirHash.reference_id(reference, "Condition")
            id && billable_code(id)
          end.uniq
        end

        def prepare_fallback
          return if @fallback_prepared

          @fallback_prepared = true
          @fallback_codes = resolved_fallback
        end

        def resolved_fallback
          return nil if @fallback_blocked || @encounter_refs.empty?

          codes_for(@encounter_refs)
        end

        def code_for(reference)
          id = FhirHash.reference_id(reference, "Condition")
          return missing_reference if id.nil?
          return @resolved[id] if @resolved.key?(id)
          return nil if @blocked[id]

          resolve_id(id)
        end

        def resolve_id(id)
          outcome = condition_outcome(id)
          return block_condition(id, outcome) if outcome.is_a?(Symbol)

          @resolved[id] = outcome
        end

        def billable_code(id)
          outcome = condition_outcome(id)
          outcome.is_a?(String) ? outcome : nil
        end

        # The billable code for `id`, or the problem code that stops it. No
        # ICD-10-CM code is unresolved. Two distinct ICD-10-CM codes, two
        # Conditions with that id, or a non-billable verificationStatus is
        # not billable.
        def condition_outcome(id)
          return :diagnosis_not_billable if @duplicate_ids[id]

          condition = @conditions[id]
          code = icd10_code(condition)
          return :diagnosis_unresolved if code.nil?
          return :diagnosis_not_billable if code == AMBIGUOUS
          return :diagnosis_not_billable unless billable?(condition)

          code
        end

        def block_condition(id, code)
          @blocked[id] = true
          @problems << ChargeProblem.new(code: code, reference: "Condition/#{id}")
          nil
        end

        def missing_reference
          @problems << ChargeProblem.new(code: :diagnosis_unresolved, reference: nil)
          nil
        end

        # Absent verificationStatus may be billed. When it is present, every
        # coding must be condition-ver-status and confirmed, provisional, or
        # differential. Order does not matter. One coding from another system
        # is enough to refuse the condition.
        def billable?(condition)
          return false unless condition.is_a?(Hash)

          node = condition["verificationStatus"]
          return true if node.nil?

          verification_billable?(node)
        end

        def verification_billable?(node)
          codings = verification_codings(node)
          return false if codings.empty?

          codings.all? { |coding| billable_verification_coding?(coding) }
        end

        def verification_codings(node)
          return [] unless node.is_a?(Hash)

          listed = node["coding"]
          return listed if listed.is_a?(Array)

          [ node ]
        end

        def billable_verification_coding?(coding)
          return false unless coding.is_a?(Hash)
          return false unless coding["system"] == CONDITION_VER_STATUS_SYSTEM

          BILLABLE_VERIFICATION.include?(coding["code"])
        end

        def index_conditions(conditions)
          index = {}
          return index unless conditions.is_a?(Array)

          conditions.each { |condition| store_condition(index, condition) }
          index
        end

        # A second Condition with an id already seen marks that id duplicate:
        # neither copy is billed.
        def store_condition(index, condition)
          return unless condition.is_a?(Hash)

          id = condition["id"]
          return unless id.is_a?(String) && !id.empty?

          @duplicate_ids[id] = true if index.key?(id)
          index[id] = condition
        end

        def icd10_code(condition)
          return nil unless condition.is_a?(Hash)

          FhirHash.coded(condition["code"], ICD10_CM_SYSTEM)
        end
      end

      Modality = Data.define(:name, :place_of_service, :modifiers)
      DiagnosisPlan = Data.define(:codes, :principal_only)

      def self.build(encounter:, procedures:, conditions:, coverage:, price_list:)
        new(encounter:, procedures:, conditions:, coverage:, price_list:).build
      end

      def initialize(encounter:, procedures:, conditions:, coverage:, price_list:)
        @encounter = FhirHash.new(encounter)
        @procedures = procedures.is_a?(Array) ? procedures : []
        @conditions = conditions.is_a?(Array) ? conditions : []
        @price_list = price_list
        @problems = []
        @coverage_payer_problem = nil
        @audio_only_modifier_invalid = false
        @coverage = read_coverage(coverage)
      end

      def build
        return unfinished_result unless finished?
        return unknown_modality_result if (@modality = resolve_modality).nil?
        return invalid_audio_modifier_result if invalid_audio_modifier?

        assemble
      end

      private

      def unfinished_result
        result(problems: [ problem(:encounter_not_finished) ])
      end

      def unknown_modality_result
        result(problems: [ problem(:encounter_modality_unknown) ])
      end

      def invalid_audio_modifier_result
        result(problems: [ problem(:audio_only_modifier_invalid, @coverage&.identifier) ])
      end

      def invalid_audio_modifier?
        @audio_only_modifier_invalid && @modality.name == :audio_only
      end

      def assemble
        @diagnoses = DiagnosisList.new(@conditions)
        ranks = invalid_rank_problems
        @diagnoses.block_fallback if ranks.any? || @encounter.list("diagnosis") == MALFORMED
        @diagnoses.use_encounter(ranked_condition_references)
        collect_lines
        rendering, extra = rendering_outcome
        result(
          lines: numbered_lines,
          diagnoses: @diagnoses.items,
          problems: @diagnoses.problems + ranks + @problems + extra,
          rendering_provider_npi: rendering
        )
      end

      def collect_lines
        @lines = []
        @line_codes = []
        @npis = []
        @line_refs = []
        @npi_conflicts = []
        @seen_procedure_ids = {}
        @missing_procedure_id = false
        @procedures.each { |procedure| consider_procedure(procedure) }
      end

      def consider_procedure(raw)
        procedure = accepted_procedure(raw)
        return unless procedure

        reference = procedure.reference("Procedure")
        code = charge_code(procedure, reference)
        return if code.nil?

        date = serviced_date(procedure)
        return add_problem(:serviced_date_missing, reference) if date.nil?

        plan = diagnosis_plan(procedure, reference)
        return if plan.nil?

        build_priced_line(procedure, reference, code, date, plan)
      end

      def accepted_procedure(raw)
        procedure = readable_procedure(raw)
        return nil if procedure.nil? || rejected_procedure?(procedure)

        procedure
      end

      def readable_procedure(raw)
        unless raw.is_a?(Hash)
          add_problem(:procedure_not_in_encounter)
          return nil
        end

        procedure = FhirHash.new(raw)
        return procedure if procedure.string_at("id")

        record_missing_procedure_id
        nil
      end

      # No id, so no FHIR reference. One problem covers every such procedure.
      def record_missing_procedure_id
        return if @missing_procedure_id

        @missing_procedure_id = true
        add_problem(:procedure_missing_id)
      end

      def rejected_procedure?(procedure)
        reference = procedure.reference("Procedure")
        problem = gate_problem(procedure)
        return false if problem.nil?

        add_problem(problem, reference)
        true
      end

      def gate_problem(procedure)
        return :duplicate_procedure if duplicate_procedure?(procedure)
        return :procedure_not_in_encounter unless in_encounter?(procedure)
        return :procedure_not_completed unless completed?(procedure)

        nil
      end

      def build_priced_line(procedure, reference, code, date, plan)
        amount = billable_amount(quoted_price(code))
        return add_problem(:no_price, reference) if amount.nil?

        pointed_at = @diagnoses.commit(plan.codes, principal_only: plan.principal_only)
        append_line(procedure, reference, code, date, pointed_at, amount)
      end

      def append_line(procedure, reference, code, date, pointed_at, amount)
        @lines << claim_line(procedure, code, date, amount)
        @line_codes << pointed_at
        @npis << line_npi(procedure)
        @line_refs << reference
      end

      # Pointers are set once every line is known, so the claim diagnoses
      # can be numbered encounter list first.
      def numbered_lines
        sequences = @diagnoses.number
        @lines.zip(@line_codes).map do |line, codes|
          line.with(diagnosis_sequences: codes.map { |code| sequences.fetch(code) }.freeze)
        end
      end

      def claim_line(procedure, code, date, amount)
        ClaimLine.new(
          sequence: @lines.length + 1,
          procedure_code: code,
          modifiers: @modality.modifiers,
          place_of_service: @modality.place_of_service,
          encounter_modality: @modality.name,
          serviced_date: date,
          billed_amount: amount,
          currency: CURRENCY,
          units: UNITS,
          documented_minutes: documented_minutes(procedure),
          diagnosis_sequences: [].freeze
        )
      end

      # A reasonReference present but not an array is unresolved and never
      # falls back to the encounter.
      def diagnosis_plan(procedure, reference)
        reasons = reason_references(procedure)
        return reject_diagnosis(reference, :diagnosis_unresolved) if reasons == MALFORMED
        return fallback_plan(reference) if reasons.nil?

        reason_plan(reasons, reference)
      end

      def reason_plan(reasons, reference)
        codes = @diagnoses.codes_for(reasons)
        return reject_diagnosis(reference, :no_diagnosis) if codes.nil?
        return reject_diagnosis(reference, :too_many_diagnoses) if codes.length > MAX_DIAGNOSIS_POINTERS

        DiagnosisPlan.new(codes: codes, principal_only: false)
      end

      def fallback_plan(reference)
        codes = @diagnoses.fallback_codes
        return reject_diagnosis(reference, :no_diagnosis) if codes.nil?

        DiagnosisPlan.new(codes: codes, principal_only: true)
      end

      def reject_diagnosis(reference, code)
        add_problem(code, reference)
        nil
      end

      def reason_references(procedure)
        refs = procedure.list("reasonReference")
        return MALFORMED if refs == MALFORMED
        return nil if refs.empty?

        refs.map { |item| item.is_a?(Hash) ? item["reference"] : nil }
      end

      # No CPT or HCPCS coding is :procedure_code_missing (could not
      # determine). Two distinct codes, or one that is present but not a
      # String, is :procedure_code_ambiguous. One real code outside the set
      # is :code_not_in_charge_set (determined no).
      def charge_code(procedure, reference)
        codes = FhirHash.procedure_codes(procedure.dig("code"))
        return reject_procedure_code(:procedure_code_missing, reference) if codes.empty?
        if codes.length > 1 || codes.include?(MALFORMED)
          return reject_procedure_code(:procedure_code_ambiguous, reference)
        end
        return codes.first if CHARGE_CODES.include?(codes.first)

        reject_procedure_code(:code_not_in_charge_set, reference)
      end

      def reject_procedure_code(code, reference)
        add_problem(code, reference)
        nil
      end

      # performedDateTime when that element is present, otherwise
      # performedPeriod.start. The period end is never the service date.
      # A present value is kept even when it is not a date, so a malformed
      # performedDateTime does not fall through to the period.
      def serviced_date(procedure)
        FhirHash.written_date(serviced_instant(procedure))
      end

      def serviced_instant(procedure)
        performed = procedure.dig("performedDateTime")
        return performed unless performed.nil?

        procedure.dig("performedPeriod", "start")
      end

      # performed[x] is a choice: minutes come from performedPeriod only when
      # performedDateTime is absent.
      def documented_minutes(procedure)
        return nil unless procedure.dig("performedDateTime").nil?

        FhirHash.minutes_between(
          procedure.dig("performedPeriod", "start"),
          procedure.dig("performedPeriod", "end")
        )
      end

      def quoted_price(code)
        return nil unless @price_list.respond_to?(:call)

        @price_list.call(code, @modality.modifiers.dup)
      end

      # A positive finite BigDecimal, or a positive Integer as BigDecimal.
      # Anything else, zero and Floats included, is no price.
      def billable_amount(amount)
        case amount
        when BigDecimal then amount if amount.finite? && amount.positive?
        when Integer then BigDecimal(amount) if amount.positive?
        end
      end

      # Practitioner NPIs only. An actor counts when its reference starts with
      # Practitioner/, or when it has no reference and its type is Practitioner.
      # The reference wins over type. An identifier or display alone does not
      # count. Every Practitioner performer must resolve to one valid NPI: if
      # any does not, or `performer` is not an array, the line's NPI is
      # unresolved. Two different NPIs on one procedure, on one actor or
      # across actors, are ambiguous. Either way the line is built and the
      # NPI is nil.
      def line_npi(procedure)
        outcomes = practitioner_outcomes(procedure)
        unresolved = outcomes.include?(nil)
        distinct = outcomes.uniq
        conflict = !unresolved && (distinct.include?(AMBIGUOUS) || distinct.length > 1)
        @npi_conflicts << conflict
        unresolved || conflict ? nil : distinct.first
      end

      # One entry per Practitioner performer: its NPI, nil when it has no
      # valid NPI, or AMBIGUOUS. [nil] when `performer` is malformed.
      def practitioner_outcomes(procedure)
        performers = procedure.list("performer")
        return [ nil ] if performers == MALFORMED

        practitioners = performers.filter_map do |performer|
          actor = actor_hash(performer)
          actor if actor && practitioner_actor?(actor)
        end
        practitioners.map { |actor| FhirHash.npi(actor["identifier"]) }
      end

      def actor_hash(performer)
        return nil unless performer.is_a?(Hash)

        actor = performer["actor"]
        actor.is_a?(Hash) ? actor : nil
      end

      def practitioner_actor?(actor)
        reference = actor["reference"]
        if reference.is_a?(String) && !reference.empty?
          return reference.start_with?("Practitioner/")
        end

        reference.nil? && actor["type"] == "Practitioner"
      end

      def rendering_outcome
        return [ nil, [] ] if @npis.empty?

        [ chosen_npi, rendering_problems ]
      end

      def chosen_npi
        distinct = @npis.uniq
        distinct.length == 1 ? distinct.first : nil
      end

      def rendering_problems
        problems = missing_npi_problems
        problems << problem(:multiple_rendering_providers) if multiple_rendering_providers?
        problems
      end

      def multiple_rendering_providers?
        @npi_conflicts.any? || @npis.compact.uniq.length > 1
      end

      def missing_npi_problems
        @npis.each_with_index.filter_map do |npi, index|
          next if npi || @npi_conflicts[index]

          problem(:rendering_provider_missing, @line_refs[index])
        end
      end

      def duplicate_procedure?(procedure)
        id = procedure.string_at("id")
        return false if id.nil?
        return true if @seen_procedure_ids[id]

        @seen_procedure_ids[id] = true
        false
      end

      # Procedure.encounter.reference must be exactly Encounter/<id>.
      def in_encounter?(procedure)
        id = encounter_id
        return false if id.nil?

        FhirHash.reference_id(procedure.dig("encounter", "reference"), "Encounter") == id
      end

      def completed?(procedure)
        procedure.dig("status") == COMPLETED_STATUS
      end

      def finished?
        @encounter.dig("status") == FINISHED_STATUS
      end

      def encounter_id
        @encounter.string_at("id")
      end

      def resolve_modality
        case class_code
        when AMBULATORY_CLASS then ambulatory_modality
        when VIRTUAL_CLASS then virtual_modality
        end
      end

      # In person only when no type states a mode other than PHYSICAL, no
      # type is ambiguous, and no eligible location is home or unknown.
      def ambulatory_modality
        return nil unless [ nil, :in_person ].include?(stated_remote_mode)
        return nil if %i[home unknown].include?(stated_place)

        modality_row(:in_person)
      end

      # Exactly one of video and audio-only, and home or another place.
      def virtual_modality
        mode = stated_remote_mode
        place = stated_place
        return nil unless %i[video audio_only].include?(mode) && %i[home other].include?(place)

        home = place == :home
        return audio_modality(home) if mode == :audio_only

        modality_row(home ? :telehealth_patient_home : :telehealth_other)
      end

      def audio_modality(home)
        row = MODALITY_BILLING.fetch(:audio_only)
        place = home ? row[:home_place_of_service] : row[:place_of_service]
        Modality.new(name: :audio_only, place_of_service: place, modifiers: audio_modifiers(row))
      end
      def modality_row(name)
        row = MODALITY_BILLING.fetch(name)
        Modality.new(
          name: name,
          place_of_service: row[:place_of_service],
          modifiers: row[:modifiers].dup.freeze
        )
      end

      def audio_modifiers(row)
        override = @coverage&.audio_only_modifier
        chosen = override.nil? || override.empty? ? row[:modifiers] : [ override ]
        chosen.dup.freeze
      end

      def class_code
        node = @encounter.dig("class")
        return nil if multiple_class_codings?(node)

        FhirHash.coded(node, ACT_CODE_SYSTEM)
      end

      def multiple_class_codings?(node)
        codings = node.is_a?(Hash) ? node["coding"] : nil
        codings.is_a?(Array) && codings.length > 1
      end

      # :video, :audio_only, :in_person, nil when no type states a mode, or
      # :ambiguous when `type` is not an array, a type concept is ambiguous,
      # a participation mode is one this builder does not bill, or the
      # types state more than one mode.
      def stated_remote_mode
        types = @encounter.list("type")
        return :ambiguous if types == MALFORMED

        signals = types.flat_map { |type| type_signals(type) }.uniq
        return :ambiguous if signals.include?(:ambiguous)
        return :ambiguous if signals.length > 1

        signals.first
      end

      # 185317003 counts only in SNOMED CT; PHONE, VIDEOCONF, and PHYSICAL
      # only in v3-ParticipationMode. Any other participation mode code is
      # ambiguous.
      def type_signals(type)
        snomed = FhirHash.coded(type, SNOMED_SYSTEM)
        mode = FhirHash.coded(type, PARTICIPATION_MODE_SYSTEM)
        return [ :ambiguous ] if snomed == AMBIGUOUS || mode == AMBIGUOUS

        signals = []
        signals << :audio_only if snomed == TELEPHONE_ENCOUNTER_CODE
        signals << participation_mode_signal(mode) unless mode.nil?
        signals
      end

      def participation_mode_signal(mode)
        case mode
        when PHONE_PARTICIPATION_MODE then :audio_only
        when VIDEO_PARTICIPATION_MODE then :video
        when PHYSICAL_PARTICIPATION_MODE then :in_person
        else :ambiguous
        end
      end

      # :home, :other, nil when no eligible location states a place, or
      # :unknown when `location` is not an array, an eligible location's
      # place is unknown, or eligible locations state both home and another
      # place. Only the HL7 location-physical-type system counts.
      def stated_place
        locations = @encounter.list("location")
        return :unknown if locations == MALFORMED

        places = eligible_locations(locations).filter_map { |location| location_place(location) }.uniq
        return :unknown if places.include?(:unknown) || places.length > 1

        places.first
      end

      # nil when the location states no physical type in the HL7 system,
      # :unknown when that type is ambiguous or not an R4 code.
      def location_place(location)
        code = FhirHash.coded(location["physicalType"], LOCATION_PHYSICAL_TYPE_SYSTEM)
        return nil if code.nil?
        return :unknown unless LOCATION_PHYSICAL_TYPE_CODES.include?(code)

        code == HOME_PHYSICAL_TYPE ? :home : :other
      end

      def eligible_locations(locations)
        locations.select do |location|
          location.is_a?(Hash) && eligible_location_status?(location["status"])
        end
      end

      def eligible_location_status?(status)
        status.nil? || ELIGIBLE_LOCATION_STATUSES.include?(status)
      end

      def ranked_condition_references
        usable_diagnosis_entries.sort_by { |entry, index| rank_key(entry, index) }
                                .map { |entry, _index| condition_reference(entry) }
      end

      def usable_diagnosis_entries
        diagnosis_entries.reject { |entry, _index| invalid_rank?(entry) }
      end

      def invalid_rank_problems
        problems = diagnosis_entries.filter_map { |entry, _index| rank_problem(entry) }
        problems << ambiguous_rank_problem if duplicate_diagnosis_rank? || unranked_diagnoses?
        problems
      end

      # Two or more encounter diagnoses and none ranked state no principal.
      def unranked_diagnoses?
        entries = diagnosis_entries
        entries.length > 1 && entries.all? { |entry, _index| entry["rank"].nil? }
      end

      def ambiguous_rank_problem
        problem(:diagnosis_rank_ambiguous, @encounter.reference("Encounter"))
      end

      def duplicate_diagnosis_rank?
        ranks = positive_diagnosis_ranks
        ranks.uniq.length != ranks.length
      end

      def positive_diagnosis_ranks
        diagnosis_entries.filter_map do |entry, _index|
          rank = entry["rank"]
          rank if positive_rank?(rank)
        end
      end

      def rank_problem(entry)
        return nil unless invalid_rank?(entry)

        problem(:diagnosis_rank_invalid, condition_reference_for(entry))
      end

      def invalid_rank?(entry)
        rank = entry["rank"]
        !rank.nil? && !positive_rank?(rank)
      end

      def positive_rank?(rank)
        rank.is_a?(Integer) && rank.positive?
      end

      def condition_reference(entry)
        FhirHash.dig_at(entry, "condition", "reference")
      end

      def condition_reference_for(entry)
        id = FhirHash.reference_id(condition_reference(entry), "Condition")
        return nil if id.nil?

        "Condition/#{id}"
      end

      # Encounter.diagnosis present but not an array has no entries; the
      # caller blocks the fallback.
      def diagnosis_entries
        entries = @encounter.list("diagnosis")
        return [] if entries == MALFORMED

        entries.each_with_index.filter_map do |entry, index|
          [ entry, index ] if entry.is_a?(Hash)
        end
      end

      def rank_key(entry, index)
        rank = entry["rank"]
        positive_rank?(rank) ? [ 0, rank, index ] : [ 1, 0, index ]
      end

      def read_coverage(raw)
        return nil unless raw.is_a?(Hash)

        fhir = FhirHash.new(raw)
        Coverage.new(
          payer_identifier: payer_identifier_for(fhir),
          identifier: fhir.reference("Coverage"),
          status: fhir.string_at("status"),
          relationship: nil,
          audio_only_modifier: audio_modifier_for(fhir)
        )
      end

      # payor[0] only. An Organization reference, or no reference with type
      # Organization, may supply the identifier. Any other payor, or a payor
      # element that is not an array, is a problem and its identifier is not
      # copied onto the charge set.
      def payer_identifier_for(fhir)
        payors = fhir.list("payor")
        payor = payors == MALFORMED ? MALFORMED : payors.first
        return nil if payor.nil?
        return organization_payer_identifier(payor) if organization_payor?(payor)

        @coverage_payer_problem = problem(:coverage_payer_not_organization, fhir.reference("Coverage"))
        nil
      end

      def organization_payer_identifier(payor)
        FhirHash.identifier_value(payor["identifier"])
      end

      def organization_payor?(payor)
        return false unless payor.is_a?(Hash)

        reference = payor["reference"]
        if reference.is_a?(String) && !reference.empty?
          return reference.start_with?("Organization/")
        end

        reference.nil? && payor["type"] == "Organization"
      end

      # A blank extension is no override. One distinct valueCode of exactly
      # two uppercase letters or digits is kept; the same value twice is one
      # value. Two distinct values, a non-String valueCode, another value[x],
      # an extension element that is not an array, or any other text is
      # refused and not copied.
      def audio_modifier_for(fhir)
        values = fhir.extension_codes(AUDIO_ONLY_MODIFIER_EXTENSION)
        return nil if values == []
        return values.first if acceptable_audio_modifiers?(values)

        @audio_only_modifier_invalid = true
        nil
      end

      def acceptable_audio_modifiers?(values)
        values != MALFORMED && values.length == 1 && AUDIO_ONLY_MODIFIER_FORMAT.match?(values.first)
      end

      def result(lines: [], diagnoses: [], problems: [], rendering_provider_npi: nil)
        ChargeSet.new(
          encounter_reference: @encounter.reference("Encounter"),
          lines: lines,
          diagnoses: diagnoses,
          coverage: @coverage,
          problems: problems + coverage_payer_problems,
          rendering_provider_npi: rendering_provider_npi
        )
      end

      def coverage_payer_problems
        return [] if @coverage_payer_problem.nil?

        [ @coverage_payer_problem ]
      end

      def problem(code, reference = nil)
        ChargeProblem.new(code: code, reference: reference)
      end

      def add_problem(code, reference = nil)
        @problems << problem(code, reference)
      end

      private_constant :FhirHash, :DiagnosisList, :DiagnosisPlan, :Modality
    end
  end
end
