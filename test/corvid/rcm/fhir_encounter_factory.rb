# frozen_string_literal: true

require "bigdecimal"

# Synthetic FHIR R4 resource hashes for ChargeBuilder specs. No real NPIs or names.
module Corvid::Rcm::FhirEncounterFactory
  module_function

  CPT = "http://www.ama-assn.org/go/cpt"
  HCPCS = "https://www.cms.gov/Medicare/Coding/HCPCSReleaseCodeSets"
  ICD10 = "http://hl7.org/fhir/sid/icd-10-cm"
  NPI = "http://hl7.org/fhir/sid/us-npi"
  ACT_CODE = "http://terminology.hl7.org/CodeSystem/v3-ActCode"
  LOCATION_PHYSICAL = "http://terminology.hl7.org/CodeSystem/location-physical-type"
  SNOMED = "http://snomed.info/sct"
  TELEPHONE_ENCOUNTER = "185317003"
CONSULTATION_ENCOUNTER = "11429006"
PARTICIPATION_MODE = "http://terminology.hl7.org/CodeSystem/v3-ParticipationMode"
VIDEOCONF = "VIDEOCONF"
PHONE = "PHONE"

  RENDERING_NPI = "1999999992"
  SECOND_RENDERING_NPI = "1234567893"
  SERVICE_INSTANT = "2026-08-15T14:00:00-07:00"
  SERVICE_DATE = Date.new(2026, 8, 15)
  CONDITION_VERIFICATION = "http://terminology.hl7.org/CodeSystem/condition-ver-status"

  PHI_TRAP_NOTE = "SYNTH-PHI-TRAP DO NOT EMIT"

  def encounter(id: "enc-synth-1", status: "finished", class_code: "AMB", class_system: ACT_CODE,
                class_codings: nil, at_home: false, audio_only_type: false, video_type: false,
                phone_mode_type: false, type_concepts: nil, location_physical_type: nil,
                location_physical_codings: nil,
                location_physical_system: LOCATION_PHYSICAL, locations: nil,
                telephone_type_system: SNOMED, diagnosis: [], **extra)
    klass =
      if class_codings
        { "coding" => class_codings }
      else
        { "system" => class_system, "code" => class_code }
      end
    resource = {
      "resourceType" => "Encounter",
      "id" => id,
      "status" => status,
      "class" => klass,
      "diagnosis" => diagnosis,
      "text" => { "div" => PHI_TRAP_NOTE }
    }.merge(extra)
    if locations
      resource["location"] = locations
    elsif location_physical_codings
      resource["location"] = [ {
        "location" => { "reference" => "Location/loc-synth-room" },
        "physicalType" => { "coding" => location_physical_codings }
      } ]
    elsif location_physical_type
      resource["location"] = [ {
        "location" => { "reference" => "Location/loc-synth-room" },
        "physicalType" => {
          "coding" => [ { "system" => location_physical_system, "code" => location_physical_type } ]
        }
      } ]
    elsif at_home
      resource["location"] = [ {
        "location" => { "reference" => "Location/loc-synth-home" },
        "physicalType" => {
          "coding" => [ { "system" => location_physical_system, "code" => "ho" } ]
        }
      } ]
    end
    types = []
    types << type_concept(coding(telephone_type_system, TELEPHONE_ENCOUNTER)) if audio_only_type
    types << type_concept(coding(PARTICIPATION_MODE, VIDEOCONF)) if video_type
    types << type_concept(coding(PARTICIPATION_MODE, PHONE)) if phone_mode_type
    types.concat(type_concepts) if type_concepts
    resource["type"] = types unless types.empty?
    resource
  end

  def coding(system, code)
    { "system" => system, "code" => code }
  end

  # One CodeableConcept carrying the given codings, for Encounter.type.
  def type_concept(*codings)
    { "coding" => codings }
  end

  # One Encounter.location entry whose physicalType carries the given codings.
  def location_entry(*codings, status: nil, id: "loc-synth-room")
    entry = { "location" => { "reference" => "Location/#{id}" } }
    entry["status"] = status unless status.nil?
    entry["physicalType"] = { "coding" => codings } unless codings.empty?
    entry
  end

  def encounter_diagnosis_ref(condition_id, rank: nil)
    entry = { "condition" => { "reference" => "Condition/#{condition_id}" } }
    entry["rank"] = rank unless rank.nil?
    entry
  end

  def procedure(id:, encounter_id:, code:, status: "completed", npi: RENDERING_NPI,
                performed_at: SERVICE_INSTANT, performed_end: nil, performed_date_time: nil,
                reason_condition_ids: [], code_codings: nil, code_system: CPT, performers: nil,
                note: PHI_TRAP_NOTE)
    codings =
      if code_codings
        code_codings
      else
        [ { "system" => code_system, "code" => code } ]
      end
    resource = {
      "resourceType" => "Procedure",
      "status" => status,
      "encounter" => { "reference" => "Encounter/#{encounter_id}" },
      "code" => { "coding" => codings },
      "note" => [ { "text" => note } ]
    }
    resource["id"] = id unless id.nil?
    resource["performer"] =
      if performers
        performers
      else
        [ { "actor" => performer_actor(npi) } ]
      end
    if performed_end
      resource["performedPeriod"] = { "start" => performed_at, "end" => performed_end }
    end
    if !performed_date_time.nil?
      resource["performedDateTime"] = performed_date_time
    elsif performed_end.nil? && !performed_at.nil?
      resource["performedDateTime"] = performed_at
    end
    unless reason_condition_ids.empty?
      resource["reasonReference"] = reason_condition_ids.map do |cid|
        { "reference" => "Condition/#{cid}" }
      end
    end
    resource
  end

  # A Procedure.code that states its code as a bare {system, code} on the
  # concept itself, optionally beside `coding` entries.
  def bare_procedure_code(code, system: CPT, codings: nil)
    concept = { "system" => system, "code" => code }
    concept["coding"] = codings unless codings.nil?
    concept
  end

  # One Procedure.reasonCode entry: a diagnosis stated as a code, not a reference.
  def reason_code(icd10)
    { "coding" => [ { "system" => ICD10, "code" => icd10 } ] }
  end

  def performer_actor(npi)
    actor = {
      "reference" => "Practitioner/pr-synth-1",
      "type" => "Practitioner"
    }
    actor["identifier"] = [ { "system" => NPI, "value" => npi } ] unless npi.nil?
    actor
  end

  def untyped_identifier_performer(npi: RENDERING_NPI)
    {
      "actor" => {
        "identifier" => [ { "system" => NPI, "value" => npi } ]
      }
    }
  end

  def practitioner_performer(npi: RENDERING_NPI, reference: nil)
    actor =
      if reference
        { "reference" => reference }
      else
        performer_actor(npi)
      end
    { "actor" => actor }
  end

  STAFF_ID_SYSTEM = "http://example.org/staff-id"

  def practitioner_performer_with_identifiers(reference: "Practitioner/pr-synth-staff", identifiers:)
    {
      "actor" => {
        "reference" => reference,
        "type" => "Practitioner",
        "identifier" => identifiers
      }
    }
  end

  def organization_performer(npi: RENDERING_NPI)
    {
      "actor" => {
        "type" => "Organization",
        "identifier" => [ { "system" => NPI, "value" => npi } ]
      }
    }
  end

  def practitioner_reference_performer(npi: RENDERING_NPI)
    {
      "actor" => {
        "reference" => "Practitioner/pr-synth-2",
        "identifier" => [ { "system" => NPI, "value" => npi } ]
      }
    }
  end

  def condition(id:, icd10: nil, snomed_code: nil, verification_status: nil,
                verification_codings: nil, verification_system: CONDITION_VERIFICATION,
                code_codings: nil, note: PHI_TRAP_NOTE)
    coding = []
    coding << { "system" => ICD10, "code" => icd10 } if icd10
    coding << { "system" => SNOMED, "code" => snomed_code } if snomed_code
    coding = code_codings if code_codings
    resource = {
      "resourceType" => "Condition",
      "id" => id,
      "code" => { "coding" => coding },
      "note" => [ { "text" => note } ]
    }
    if verification_codings
      resource["verificationStatus"] = { "coding" => verification_codings }
    elsif verification_status
      resource["verificationStatus"] = {
        "coding" => [ { "system" => verification_system, "code" => verification_status } ]
      }
    end
    resource
  end

  AUDIO_ONLY_MODIFIER_URL = "https://corvid.example/fhir/StructureDefinition/audio-only-modifier"

  def coverage(id: "cov-synth-1", status: "active", member_id: "MEMBER-SYNTH-999",
               payer_identifier: "PAYER-SYNTH-01", payor: nil, audio_only_modifier: nil)
    default_payor = {
      "reference" => "Organization/org-payer-synth-1",
      "identifier" => { "value" => payer_identifier }
    }
    resource = {
      "resourceType" => "Coverage",
      "id" => id,
      "status" => status,
      "identifier" => [ { "value" => member_id } ],
      "payor" => payor.nil? ? [ default_payor ] : payor,
      "subscriber" => {
        "name" => [ { "given" => [ "SYNTH-SUB-GIVEN" ], "family" => "SYNTH-SUB-FAMILY" } ],
        "birthDate" => "1988-04-02",
        "gender" => "female"
      }
    }
    if audio_only_modifier
      resource["extension"] = [ {
        "url" => AUDIO_ONLY_MODIFIER_URL,
        "valueCode" => audio_only_modifier
      } ]
    end
    resource
  end

  # One Coverage.extension entry carrying the audio-only modifier override.
  def audio_only_extension(value, key: "valueCode")
    { "url" => AUDIO_ONLY_MODIFIER_URL, key => value }
  end

  def flat_price(amount = BigDecimal("150.00"))
    ->(_code, _modifiers) { amount }
  end

  def price_map(map)
    ->(code, modifiers) { map.fetch([ code, Array(modifiers) ], map[code]) }
  end
end
