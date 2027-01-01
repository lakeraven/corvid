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
    # Present in the wrong shape is never absent, at every level the builder
    # reads. An element FHIR defines as an array (type, location, diagnosis,
    # coding, reasonReference, performer, payor, extension, identifier) that
    # is present as anything else, or that holds any element that is not a
    # Hash, is malformed. A CodeableConcept that is not a Hash, a coding
    # whose system is not a String, or a coding in the required system
    # whose code is not a non-empty String is ambiguous. A location status
    # that is not a String makes the place unknown. Each fails closed with
    # a named problem; no bad element is skipped. Ids follow the FHIR id
    # grammar (FHIR_ID); an id outside it, free text included, is
    # unreadable and never copied. References are read only as the
    # relative "<type>/<id>" with such an id; an absolute URL, a versioned
    # reference, "", or a non-String is unreadable, never absent. Top-level
    # inputs follow the same rule: an encounter or coverage that is not a
    # Hash, or whose id is present but outside the FHIR id grammar, or
    # whose status is present but not a non-empty String, is
    # :encounter_malformed or :coverage_malformed, and procedures that are
    # not an Array (nil included) are :procedures_malformed. Each is the
    # only problem and no line is built.
    #
    # Only Encounter.status "finished" produces lines. An unknown,
    # ambiguous, or contradictory modality stops the build with
    # :encounter_modality_unknown. Class must come from v3-ActCode as one
    # coding; more than one coding does not resolve. Encounter.type states
    # audio-only with SNOMED CT 185317003 or PHONE in v3-ParticipationMode,
    # video with VIDEOCONF, and in person with PHYSICAL there; any other
    # participation mode is ambiguous, and the same codes in another system
    # do not count. A location is eligible when its status is absent,
    # "active", or "completed", and ignored when it is "planned" or
    # "reserved"; any other status makes the place unknown. Only the HL7 R4 location-physical-type codes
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
    # has a readable id, is completed, belongs to this encounter (its
    # encounter.reference is exactly Encounter/<id>), is the first copy
    # of its id, carries one charge-set code from CPT or HCPCS in
    # Procedure.code by the coded-lookup rule (a bare coding included), has a valid
    # serviced date, every diagnosis it uses resolves to a billable
    # ICD-10-CM condition, and has a positive finite price from the injected
    # price list. A BigDecimal is kept and a positive Integer is converted to
    # BigDecimal. nil, a Float, a String, zero, a negative, NaN, or Infinity
    # is :no_price and not a line. No CPT or HCPCS coding is
    # :procedure_code_missing (could not determine); a real code outside
    # the set is :code_not_in_charge_set (determined no). Two different CPT
    # or HCPCS codes on one procedure, or one whose code is not a String,
    # are :procedure_code_ambiguous and not a line. The same code
    # repeated is one code. A missing or unreadable id is one
    # :procedure_missing_id and not a line. Anything short of a line is a
    # ChargeProblem.
    #
    # Claim diagnoses are only the diagnoses a billed line points at.
    # Those on the encounter's diagnosis list come first, in rank order;
    # those only a reasonReference names follow, in the order billed lines
    # first use them. Pointers follow that numbering. A procedure that does
    # not bill adds none. More than MAX_CLAIM_DIAGNOSES claim diagnoses is
    # :too_many_claim_diagnoses and the set has no lines. Encounter diagnoses
    # are listed in positive-integer rank order. A missing rank sorts last;
    # any other rank (a Float or String included) is invalid and the
    # encounter list is not a fallback.
    # The same positive rank on two diagnoses, or two or more diagnoses with
    # no rank (even beside ranked ones), is :diagnosis_rank_ambiguous and
    # not a fallback; one unranked diagnosis is ranked last. A readable
    # list with no invalid or ambiguous rank but no entry of rank 1 states
    # no principal: :diagnosis_principal_missing (the Encounter reference),
    # and not a fallback. Another rank is never promoted. An encounter
    # list that is not an array, or has an
    # element that is not a Hash or whose condition is not a readable
    # Condition/<id>, is :encounter_diagnosis_unreadable (the Encounter
    # reference) and not a fallback either. When the list is not a
    # fallback it imposes no claim order: claim diagnoses follow first-use
    # order across billed lines. Procedure.reasonReference,
    # in that order, supplies
    # the line's diagnosis pointers, and only when every reference resolves.
    # A procedure that states its own reasons never falls back to the
    # encounter. A reasonReference that is not an array of Hashes, or holds
    # an element with no readable relative reference (a logical reference
    # or free text included), is :diagnosis_unresolved on the Procedure,
    # and so is a reasonCode stated with no reasonReference: a code is not
    # a Condition this builder can resolve. With no reason at all the line points at the
    # principal (rank 1) only, and only when every encounter diagnosis
    # resolves to a billable code. That principal is the only fallback
    # diagnosis added to the claim. A later diagnosis is never promoted. One
    # ICD-10-CM code is one diagnosis, and a line cannot point at more than
    # four. A condition with two distinct ICD-10-CM codes, a code that is
    # not shaped like an ICD-10-CM code (ICD10_CM_FORMAT), or a Condition id
    # given twice, is :diagnosis_not_billable and never on the claim.
    # verificationStatus is billable when it is absent, or when every coding
    # (a bare {system, code} on the concept included) is in
    # condition-ver-status and the code is confirmed, provisional, or
    # differential. Any other code, a coding from another system, or a
    # concept in the wrong shape is not billable.
    #
    # performed[x] is a choice: two performed[x] elements at once are a
    # missing serviced date, whether or not they agree. The serviced date is
    # the calendar date written on performedDateTime, or on
    # performedPeriod.start when that is the element present. The period
    # end is never the service date. A malformed date or dateTime is
    # missing, and so is one that Time.iso8601 would roll forward: hour 24,
    # minute or second 60, or an impossible calendar date such as
    # 2026-02-30. A present performedDateTime that does not parse does not
    # fall through to the period. Units stay 1; performedPeriod length is
    # documented_minutes, not units, and only when performedDateTime is
    # absent, both ends are full dateTimes with an offset that pass the
    # serviced-date checks, and the span is at least one and at most 1440
    # minutes (whole minutes, floored); otherwise it is nil.
    # Rendering provider is a Practitioner
    # NPI in the US NPI system that is ten digits and passes the NPI check
    # digit (Corvid::Rcm::Npi). A malformed, blank, or missing value in that
    # system is no NPI on that line and is not copied. An actor counts when
    # its reference is the relative Practitioner/<id>, or when it has no
    # reference and its type is "Practitioner". A readable reference to
    # another resource does not count, even if the type says Practitioner.
    # An identifier in another system is not an NPI. A performer the
    # builder cannot classify (not a Hash, no actor Hash, an unreadable
    # reference, or no reference and no String type, as a logical
    # reference by identifier or display alone) makes the line's NPI
    # unresolved. Every Practitioner
    # performer must resolve to a valid NPI, or the line's NPI
    # is unresolved. Two distinct Practitioner NPIs on one procedure, on one
    # actor or across actors, are ambiguous. Coverage is the
    # reference Coverage/<id> and the FHIR status, never the member
    # identifier. It is used only when its status is "active". No status is
    # :coverage_status_missing; cancelled, draft, or entered-in-error is
    # :coverage_not_active; any other String is :coverage_status_invalid.
    # Then the charge set has no coverage, that is the only coverage
    # problem, and lines build as with no coverage. More than one payor is
    # :coverage_payer_ambiguous: no payer identifier, nothing copied, and
    # the first never wins. A single payor supplies the payer identifier only when its
    # reference is the relative Organization/<id>, or when it has no
    # reference and its type is "Organization". A Patient, RelatedPerson,
    # unreadable, or untyped payor
    # leaves the payer identifier nil, records
    # :coverage_payer_not_organization, and its identifier is not copied.
    # An Organization payor supplies it only when its identifier states
    # exactly one value matching PAYER_IDENTIFIER_FORMAT; otherwise it is
    # nil, :coverage_payer_missing, and nothing is copied.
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
      # The shape of an ICD-10-CM code: a letter, a digit, a digit or
      # letter, and an optional dot with one to four more. Free text, a
      # lowercase code, or any other text is not billable.
      ICD10_CM_FORMAT = /\A[A-Z][0-9][0-9A-Z](\.[0-9A-Z]{1,4})?\z/
      MAX_DIAGNOSIS_POINTERS = 4
      # A professional claim carries at most twelve diagnoses. More is
      # :too_many_claim_diagnoses and the set has no lines.
      MAX_CLAIM_DIAGNOSES = 12
      # The FHIR id grammar. An id, or the id of a reference, outside it is
      # unreadable: free text in an id is never copied.
      FHIR_ID = /\A[A-Za-z0-9\-.]{1,64}\z/
      # A payer identifier the charge set may carry: letters, digits, and
      # hyphens, at most 80. Anything else (spaces, names, narrative) is
      # :coverage_payer_missing and not copied.
      PAYER_IDENTIFIER_FORMAT = /\A[A-Za-z0-9\-]{1,80}\z/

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
      # FHIR R4 fm-status. Only active coverage is used; the other codes
      # state it is not, and any other text is not a status.
      ACTIVE_COVERAGE_STATUS = "active"
      INACTIVE_COVERAGE_STATUSES = %w[cancelled draft entered-in-error].freeze
      # No status, active, or completed makes a location eligible to state
      # where the patient was, at home or elsewhere. planned and reserved are
      # ignored. Any other value is not an EncounterLocationStatus code and
      # makes the place unknown.
      ELIGIBLE_LOCATION_STATUSES = %w[active completed].freeze
      IGNORED_LOCATION_STATUSES = %w[planned reserved].freeze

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

        # A FHIR element whose cardinality is 0..*. Every such element the
        # builder reads holds complex types (Coding, Identifier, Reference,
        # BackboneElement), so absent is [], an Array of Hashes is itself,
        # and anything else present, an Array holding any non-Hash element
        # included, is MALFORMED: present in the wrong shape is never read
        # as absent, and a bad element is never skipped.
        def list(*keys)
          self.class.list_value(dig(*keys))
        end

        def self.list_value(value)
          return [] if value.nil?
          return MALFORMED unless value.is_a?(Array) && value.all? { |item| item.is_a?(Hash) }

          value
        end

        # The keys of a FHIR choice element [x] that carry a value, such as
        # performedDateTime and performedPeriod for "performed".
        def choice_keys(prefix)
          @hash.keys.select do |key|
            key.is_a?(String) && key.start_with?(prefix) && key.length > prefix.length &&
              key[prefix.length].match?(/[A-Z]/) && !@hash[key].nil?
          end
        end

        def string_at(*keys)
          value = dig(*keys)
          value.is_a?(String) && !value.empty? ? value : nil
        end

        # The resource id when it follows the FHIR id grammar, else nil.
        def id
          self.class.fhir_id(dig("id"))
        end

        def reference(type)
          resource_id = id
          resource_id.nil? ? nil : "#{type}/#{resource_id}"
        end

        def self.fhir_id(value)
          value.is_a?(String) && FHIR_ID.match?(value) ? value : nil
        end

        def self.dig_at(value, *keys)
          return nil unless value.is_a?(Hash)

          value.dig(*keys)
        rescue TypeError
          nil
        end

        # The one coded-lookup rule. Every coding of one CodeableConcept in
        # `system` counts; a bare {system, code} hash is one coding. nil when
        # the concept is absent or has none, the code when there is one
        # distinct code, and AMBIGUOUS when there are two or more, or when
        # the concept is present in the wrong shape: not a Hash, a `coding`
        # that is not an array of Hashes, a system that is not a String, or
        # a coding in `system` whose code is not a non-empty String. The
        # first never wins.
        def self.coded(node, system)
          return nil if node.nil?

          found = codes_in(node, system)
          return AMBIGUOUS if found == MALFORMED
          return nil if found.empty?

          found.length == 1 ? found.first : AMBIGUOUS
        end

        def self.codes_in(node, system)
          codings = concept_codings(node)
          return MALFORMED if codings == MALFORMED

          system_codes(codings, [ system ])
        end
        private_class_method :codes_in

        # Distinct codes in `systems` across `codings`, or MALFORMED when any
        # coding's system is not a String or a coding in one of `systems`
        # has a code that is not a non-empty String.
        def self.system_codes(codings, systems)
          codes = codings.flat_map { |coding| systems.map { |system| system_code(coding, system) } }.compact
          codes.include?(MALFORMED) ? MALFORMED : codes.uniq
        end
        private_class_method :system_codes

        def self.system_code(coding, system)
          stated = coding["system"]
          return MALFORMED unless stated.nil? || stated.is_a?(String)
          return nil unless stated == system

          matching_code_text?(coding["code"]) ? coding["code"] : MALFORMED
        end
        private_class_method :system_code

        # The codings of one CodeableConcept: the node itself when it states
        # a system or code (a bare Coding), then every element of `coding`.
        # MALFORMED when the node is not a Hash or `coding` is malformed.
        def self.concept_codings(node)
          return MALFORMED unless node.is_a?(Hash)

          listed = list_value(node["coding"])
          return MALFORMED if listed == MALFORMED

          bare = node.key?("system") || node.key?("code") ? [ node ] : []
          bare + listed
        end

        # Distinct CPT and HCPCS codes on Procedure.code by the coded-lookup
        # rule: a bare {system, code} on the concept is one coding beside
        # every element of `coding`. Any coding the rule reads as malformed,
        # a Procedure.code that is present but not a Hash, or a `coding` that
        # is not an array of Hashes is [MALFORMED], a value distinct from
        # every code.
        def self.procedure_codes(code)
          return [] if code.nil?

          codings = concept_codings(code)
          return [ MALFORMED ] if codings == MALFORMED

          codes = system_codes(codings, PROCEDURE_CODE_SYSTEMS)
          codes == MALFORMED ? [ MALFORMED ] : codes
        end

        # "<Type>/<id>": a capitalised resource type and an id in the FHIR
        # id grammar.
        RELATIVE_REFERENCE = %r{\A([A-Z][A-Za-z]*)/([A-Za-z0-9\-.]{1,64})\z}

        # [type, id] of a relative reference written exactly "<type>/<id>",
        # nil when absent, and MALFORMED when present any other way: an
        # absolute URL, a versioned reference, an id outside the FHIR id
        # grammar (free text included), "", or a non-String. A resource on
        # another server is not the one held in memory.
        def self.relative_reference(value)
          return nil if value.nil?

          match = value.is_a?(String) ? RELATIVE_REFERENCE.match(value) : nil
          match ? [ match[1], match[2] ] : MALFORMED
        end

        # The id of a relative reference to `type`, or nil.
        def self.reference_id(reference, type)
          parts = relative_reference(reference)
          parts.is_a?(Array) && parts.first == type ? parts.last : nil
        end

        # How a Reference names `type`: :match, :other, or :unreadable. The
        # reference wins over type. :unreadable when the node is not a Hash,
        # its reference is present but not a relative "<type>/<id>", or it
        # has no reference and its type is absent or not a String. A logical
        # reference (an identifier or display alone) names no resource type
        # and cannot be classified.
        def self.reference_kind(node, type)
          return :unreadable unless node.is_a?(Hash)

          parts = relative_reference(node["reference"])
          return :unreadable if parts == MALFORMED
          return parts.first == type ? :match : :other if parts

          stated_type_kind(node["type"], type)
        end

        def self.stated_type_kind(stated, type)
          return :unreadable unless stated.is_a?(String)

          stated == type ? :match : :other
        end
        private_class_method :stated_type_kind

        # The one payer identifier value: every identifier's value counts,
        # and there must be exactly one distinct value matching
        # PAYER_IDENTIFIER_FORMAT. None, two, a value that is not a String,
        # one outside the format, or a malformed identifier element is nil.
        def self.payer_identifier_value(identifier)
          items = identifier_items(identifier)
          return nil if items == MALFORMED

          values = items.map { |item| item["value"] }.compact.uniq
          return nil unless values.length == 1

          value = values.first
          value.is_a?(String) && PAYER_IDENTIFIER_FORMAT.match?(value) ? value : nil
        end

        # Only the HL7 US NPI system counts. A staff id on the same
        # Practitioner is not an NPI, whichever identifier comes first. Every
        # identifier in that system counts, a blank or missing value
        # included: each must be ten digits with a valid check digit, or
        # there is no NPI and nothing is copied. An identifier element that
        # is malformed, or a system that is not a String, is no NPI. One
        # distinct value is the NPI; two distinct valid values are AMBIGUOUS.
        def self.npi(identifier)
          values = npi_values(identifier)
          return nil if values == MALFORMED || values.empty? || !values.all? { |value| Npi.valid?(value) }

          distinct = values.uniq
          distinct.length == 1 ? distinct.first : AMBIGUOUS
        end

        def self.npi_values(identifier)
          items = identifier_items(identifier)
          return MALFORMED if items == MALFORMED

          values = []
          items.each do |item|
            system = item["system"]
            return MALFORMED unless system.nil? || system.is_a?(String)

            values << item["value"] if system == NPI_SYSTEM
          end
          values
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
        # (a real calendar date, hour 00-23, minute and second 00-59, no
        # zone-less time, no malformed offset), the span must be at least
        # one minute and at most MAX_DOCUMENTED_MINUTES. Anything else is
        # nil.
        def self.minutes_between(start_value, end_value)
          return nil unless date_time?(start_value) && date_time?(end_value)

          elapsed = parsed_time(end_value) - parsed_time(start_value)
          return nil unless elapsed >= 60 && elapsed <= MAX_DOCUMENTED_MINUTES * 60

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
          return nil unless extension["url"] == url
          return MALFORMED if extension.keys.any? { |key| other_value_key?(key) }

          text = extension["valueCode"]
          return nil if text.nil?

          text.is_a?(String) ? text.strip : MALFORMED
        end

        def other_value_key?(key)
          key.is_a?(String) && key.start_with?("value") && key != "valueCode"
        end

        # One Identifier, or a list of them read by the list rule.
        def self.identifier_items(identifier)
          identifier.is_a?(Hash) ? [ identifier ] : list_value(identifier)
        end
        private_class_method :identifier_items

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
          return false unless valid_clock?(value) && valid_calendar_date?(value)

          !parsed_time(value).nil?
        end
        private_class_method :date_time?

        # Hour 24, second 60, and 2026-02-30 match the shape regex, and
        # Time.iso8601 rolls each forward. What is written on the resource
        # has to be a real calendar date, hour 00-23, minute and second
        # 00-59.
        def self.valid_clock?(value)
          value[11, 2].to_i < 24 && value[14, 2].to_i < 60 && value[17, 2].to_i < 60
        end
        private_class_method :valid_clock?

        def self.valid_calendar_date?(value)
          Date.valid_date?(value[0, 4].to_i, value[5, 2].to_i, value[8, 2].to_i)
        end
        private_class_method :valid_calendar_date?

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
          return :diagnosis_not_billable unless ICD10_CM_FORMAT.match?(code)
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
        # differential, a bare {system, code} on the concept included. Order
        # does not matter. One coding from another system, or a concept in
        # the wrong shape, is enough to refuse the condition.
        def billable?(condition)
          return false unless condition.is_a?(Hash)

          node = condition["verificationStatus"]
          return true if node.nil?

          verification_billable?(node)
        end

        def verification_billable?(node)
          codings = FhirHash.concept_codings(node)
          return false if codings == MALFORMED || codings.empty?

          codings.all? { |coding| billable_verification_coding?(coding) }
        end

        def billable_verification_coding?(coding)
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

          id = FhirHash.fhir_id(condition["id"])
          return if id.nil?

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
        @malformed_input = malformed_input(encounter, procedures, coverage)
        @encounter = FhirHash.new(encounter)
        @procedures = procedures
        @conditions = conditions.is_a?(Array) ? conditions : []
        @price_list = price_list
        @problems = []
        @coverage_problem = nil
        @audio_only_modifier_invalid = false
        @coverage = @malformed_input ? nil : read_coverage(coverage)
      end

      def build
        return result(problems: [ problem(@malformed_input) ]) if @malformed_input
        return unfinished_result unless finished?
        return unknown_modality_result if (@modality = resolve_modality).nil?
        return invalid_audio_modifier_result if invalid_audio_modifier?

        assemble
      end

      private

      # A top-level input in the wrong shape is a named problem, never an
      # empty input: an encounter that is not a Hash, procedures that are
      # not an Array (nil included), or a coverage that is present but not
      # a Hash. An encounter or coverage whose id is present but outside the
      # FHIR id grammar, or whose status is present but not a non-empty
      # String, is malformed too. No coverage at all is allowed. Conditions
      # that are not an Array resolve nothing, which already fails closed
      # per diagnosis.
      def malformed_input(encounter, procedures, coverage)
        return :encounter_malformed if malformed_resource?(encounter)
        return :procedures_malformed unless procedures.is_a?(Array)

        :coverage_malformed if !coverage.nil? && malformed_resource?(coverage)
      end

      def malformed_resource?(resource)
        return true unless resource.is_a?(Hash)

        unreadable_present?(resource["id"]) { |id| FhirHash.fhir_id(id) } ||
          unreadable_present?(resource["status"]) { |status| status.is_a?(String) && !status.empty? }
      end

      # Present and not readable: the block says whether the value reads.
      def unreadable_present?(value)
        !value.nil? && !yield(value)
      end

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
        list_problems = encounter_list_problems
        use_encounter_list(list_problems)
        collect_lines
        lines = numbered_lines
        return too_many_claim_diagnoses_result(list_problems) if @diagnoses.items.length > MAX_CLAIM_DIAGNOSES

        rendering, extra = rendering_outcome
        result(
          lines: lines,
          diagnoses: @diagnoses.items,
          problems: @diagnoses.problems + list_problems + @problems + extra,
          rendering_provider_npi: rendering
        )
      end

      # More claim diagnoses than one claim carries: no line and no
      # diagnosis is kept, and no diagnosis is dropped to make it fit.
      def too_many_claim_diagnoses_result(list_problems)
        result(problems: @diagnoses.problems + list_problems + @problems +
                         [ problem(:too_many_claim_diagnoses) ])
      end

      # Problems that stop the encounter's diagnosis list from ordering the
      # claim or being the fallback: invalid or ambiguous ranks, an element
      # the builder cannot read, and, only when none of those, a non-empty
      # list with no rank 1.
      def encounter_list_problems
        problems = invalid_rank_problems
        unless readable_encounter_diagnoses?
          problems << problem(:encounter_diagnosis_unreadable, @encounter.reference("Encounter"))
        end
        problems << problem(:diagnosis_principal_missing, @encounter.reference("Encounter")) if principal_missing?(problems)
        problems
      end

      # A list that is otherwise usable but states no rank 1 has no principal.
      def principal_missing?(problems)
        entries = diagnosis_entries
        problems.empty? && !entries.empty? && entries.none? { |entry, _index| entry["rank"] == 1 }
      end

      # The encounter's diagnosis list orders the claim and is the fallback
      # only when every element is readable and one entry has rank 1, the
      # principal. Otherwise it is neither: the fallback is blocked and the
      # claim follows first-use order across billed lines.
      def use_encounter_list(list_problems)
        if list_problems.empty?
          @diagnoses.use_encounter(ranked_condition_references)
        else
          @diagnoses.block_fallback
        end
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
        return procedure if procedure.id

        record_missing_procedure_id
        nil
      end

      # No readable id (absent, or outside the FHIR id grammar), so no FHIR
      # reference. One problem covers every such procedure.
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

      # Reasons the builder cannot read are unresolved and never fall back
      # to the encounter: a reasonReference that is malformed or holds an
      # unreadable reference, or a reasonCode stated with no reasonReference.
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

      # The reasonReference references; nil when the procedure states no
      # reason at all, and MALFORMED when it states one the builder cannot
      # read: an element with no reference (a logical reference by
      # identifier or display) or an unreadable one. A reasonCode is a
      # stated reason, not silence, and it is not a reference to a
      # Condition this builder can bill.
      def reason_references(procedure)
        refs = procedure.list("reasonReference")
        return MALFORMED if refs == MALFORMED
        return stated_reason_code?(procedure) ? MALFORMED : nil if refs.empty?

        references = refs.map { |item| item["reference"] }
        references.all? { |ref| FhirHash.relative_reference(ref).is_a?(Array) } ? references : MALFORMED
      end

      def stated_reason_code?(procedure)
        procedure.list("reasonCode") != []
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

      # performed[x] is a choice. performedDateTime when that is the one
      # element present, otherwise performedPeriod.start. Two performed[x]
      # elements at once state no service date, whether or not they agree.
      # The period end is never the service date. A present value is kept
      # even when it is not a date, so a malformed performedDateTime does
      # not fall through to the period.
      def serviced_date(procedure)
        return nil if procedure.choice_keys("performed").length > 1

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

      # Practitioner NPIs only. An actor counts when its reference is the
      # relative Practitioner/<id>, or when it has no reference and its type
      # is Practitioner. The reference wins over type. A readable reference
      # to another resource is ignored. Every Practitioner performer must
      # resolve to one valid NPI: if any does not, if `performer` is not an
      # array of Hashes, or if any performer cannot be classified (its actor
      # is not a Hash, its reference is present but not a relative
      # <type>/<id>, or it has no reference and no String type, as a logical
      # reference by identifier or display alone), the line's NPI is
      # unresolved. Two different NPIs on
      # one procedure, on one actor or across actors, are ambiguous. Either
      # way the line is built and the NPI is nil.
      def line_npi(procedure)
        outcomes = practitioner_outcomes(procedure)
        unresolved = outcomes.include?(nil)
        distinct = outcomes.uniq
        conflict = !unresolved && (distinct.include?(AMBIGUOUS) || distinct.length > 1)
        @npi_conflicts << conflict
        unresolved || conflict ? nil : distinct.first
      end

      # One entry per Practitioner or unclassifiable performer: its NPI, nil
      # when it has no valid NPI or cannot be classified, or AMBIGUOUS.
      # [nil] when `performer` is malformed.
      def practitioner_outcomes(procedure)
        performers = procedure.list("performer")
        return [ nil ] if performers == MALFORMED

        performers.each_with_object([]) do |performer, outcomes|
          actor = performer["actor"]
          case FhirHash.reference_kind(actor, "Practitioner")
          when :match then outcomes << FhirHash.npi(actor["identifier"])
          when :unreadable then outcomes << nil
          end
        end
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
        id = procedure.id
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
        @encounter.id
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
      # :unknown when `location` is not an array of Hashes, a location's
      # status is present but not an EncounterLocationStatus code, an
      # eligible location's place is unknown, or eligible locations state
      # both home and another place. Only the HL7 location-physical-type
      # system counts.
      def stated_place
        locations = @encounter.list("location")
        return :unknown if locations == MALFORMED
        return :unknown unless locations.all? { |location| known_location_status?(location["status"]) }

        places = eligible_locations(locations).filter_map { |location| location_place(location) }.uniq
        return :unknown if places.include?(:unknown) || places.length > 1

        places.first
      end

      def known_location_status?(status)
        eligible_location_status?(status) || IGNORED_LOCATION_STATUSES.include?(status)
      end

      # nil when the location states no physical type in the HL7 system,
      # :unknown when that type is ambiguous, in the wrong shape, or not an
      # R4 code.
      def location_place(location)
        code = FhirHash.coded(location["physicalType"], LOCATION_PHYSICAL_TYPE_SYSTEM)
        return nil if code.nil?
        return :unknown unless LOCATION_PHYSICAL_TYPE_CODES.include?(code)

        code == HOME_PHYSICAL_TYPE ? :home : :other
      end

      def eligible_locations(locations)
        locations.select { |location| eligible_location_status?(location["status"]) }
      end

      def eligible_location_status?(status)
        status.nil? || ELIGIBLE_LOCATION_STATUSES.include?(status)
      end

      # Called only when no rank is invalid or ambiguous and every element
      # is readable.
      def ranked_condition_references
        diagnosis_entries.sort_by { |entry, index| rank_key(entry, index) }
                         .map { |entry, _index| condition_reference(entry) }
      end

      # Encounter.diagnosis is an array of Hashes, each naming a readable
      # relative Condition/<id>. A String element, an absolute URL, another
      # resource type, or a condition that is not a Hash is not skipped.
      def readable_encounter_diagnoses?
        entries = @encounter.list("diagnosis")
        entries != MALFORMED && entries.all? { |entry| condition_reference_for(entry) }
      end

      def invalid_rank_problems
        problems = diagnosis_entries.filter_map { |entry, _index| rank_problem(entry) }
        problems << ambiguous_rank_problem if duplicate_diagnosis_rank? || unranked_diagnoses?
        problems
      end

      # Two or more encounter diagnoses with no rank state no principal
      # among them, even beside a ranked one.
      def unranked_diagnoses?
        diagnosis_entries.count { |entry, _index| entry["rank"].nil? } > 1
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

      # Encounter.diagnosis that is malformed has no entries; the caller
      # blocks the fallback.
      def diagnosis_entries
        entries = @encounter.list("diagnosis")
        return [] if entries == MALFORMED

        entries.each_with_index.to_a
      end

      def rank_key(entry, index)
        rank = entry["rank"]
        positive_rank?(rank) ? [ 0, rank, index ] : [ 1, 0, index ]
      end

      # Malformed shapes are caught earlier. A coverage that is not active,
      # or whose status is absent or not an fm-status code, is not used: its
      # status problem is the only coverage problem and nothing else is read.
      def read_coverage(raw)
        return nil unless raw.is_a?(Hash)

        fhir = FhirHash.new(raw)
        status_problem = coverage_status_problem(raw["status"])
        if status_problem
          @coverage_problem = problem(status_problem, fhir.reference("Coverage"))
          return nil
        end

        Coverage.new(
          payer_identifier: payer_identifier_for(fhir),
          identifier: fhir.reference("Coverage"),
          status: fhir.string_at("status"),
          relationship: nil,
          audio_only_modifier: audio_modifier_for(fhir)
        )
      end

      def coverage_status_problem(status)
        return :coverage_status_missing if status.nil?
        return nil if status == ACTIVE_COVERAGE_STATUS
        return :coverage_not_active if INACTIVE_COVERAGE_STATUSES.include?(status)

        :coverage_status_invalid
      end

      # A payor array with more than one element, whatever its elements,
      # is :coverage_payer_ambiguous and nothing is copied. A single relative Organization/<id> reference, or no
      # reference with type Organization, may supply the identifier. Any
      # other payor, an unreadable one, or a payor element that is not an
      # array of Hashes, is :coverage_payer_not_organization and its
      # identifier is not copied onto the charge set. An Organization payor
      # without exactly one identifier value in PAYER_IDENTIFIER_FORMAT is
      # :coverage_payer_missing, and nothing is copied.
      def payer_identifier_for(fhir)
        stated = fhir.dig("payor")
        if stated.is_a?(Array) && stated.length > 1
          @coverage_problem = problem(:coverage_payer_ambiguous, fhir.reference("Coverage"))
          return nil
        end

        payors = fhir.list("payor")
        payor = payors == MALFORMED ? MALFORMED : payors.first
        return nil if payor.nil?
        return organization_payer_identifier(payor, fhir) if organization_payor?(payor)

        @coverage_problem = problem(:coverage_payer_not_organization, fhir.reference("Coverage"))
        nil
      end

      def organization_payer_identifier(payor, fhir)
        value = FhirHash.payer_identifier_value(payor["identifier"])
        @coverage_problem = problem(:coverage_payer_missing, fhir.reference("Coverage")) if value.nil?
        value
      end

      def organization_payor?(payor)
        FhirHash.reference_kind(payor, "Organization") == :match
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
          problems: problems + coverage_problems,
          rendering_provider_npi: rendering_provider_npi
        )
      end

      def coverage_problems
        return [] if @coverage_problem.nil?

        [ @coverage_problem ]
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
