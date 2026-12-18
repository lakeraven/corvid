# frozen_string_literal: true

# Value objects returned by the Corvid adapter. Per ADR 0001, they use
# `identifier` and `*_identifier` for opaque external/vault tokens, never
# `id` or `*_id` (those are reserved for Rails keys).
#
# Per ADR 0003, these are tokenized references — `identifier` is the vault
# token, not a database ID. Free-text fields are also tokens (e.g.
# ReferralReference#reason_token).

module Corvid
  PatientReference = Data.define(:identifier, :display_name, :dob, :sex, :ssn_last4) do
    def full_name = display_name
  end

  PractitionerReference = Data.define(:identifier, :display_name, :npi, :specialty) do
    def full_name = display_name
  end

  ReferralReference = Data.define(
    :identifier,
    :patient_identifier,
    :status,
    :reason_token,
    :estimated_cost,
    :medical_priority_level,
    :authorization_number,
    :emergent,
    :urgent,
    :chs_approval_status,
    :service_requested,
    :requesting_provider_identifier
  ) do
    def emergent? = emergent == true
    def urgent? = urgent == true
  end

  CareTeamMemberReference = Data.define(:practitioner_identifier, :role, :name, :status)

  # US Core problem-list or encounter diagnosis. In memory only; never
  # persisted or logged (ADR 0003).
  ConditionReference = Data.define(
    :code,
    :code_system,
    :display,
    :clinical_status,
    :category,
    :onset_date
  )

  # US Core medication request. In memory only; never persisted or logged
  # (ADR 0003).
  MedicationReference = Data.define(
    :code,
    :code_system,
    :display,
    :status,
    :authored_on,
    :dosage_text
  )

  # One billed line item from a stock FHIR R4 `Claim` (or ExplanationOfBenefit)
  # resource. This is the EHR-agnostic shape the generic FhirAdapter emits for
  # purchased/referred-care charges so PRC ingest can create a PrcObligation
  # without knowing anything about the source EHR. `procedure_code` is the
  # billed CPT/HCPCS read straight off the claim line (no vendor shorthand);
  # `billed_amount` is a BigDecimal in `currency`.
  #
  # `amount_error` distinguishes an ABSENT amount (legit nil, no error) from a
  # PRESENT-but-unparseable one (billed_amount nil, amount_error set to a
  # human-readable reason). Callers can then surface the malformed line instead
  # of silently swallowing it. Defaults to nil so existing constructors that
  # don't set it keep working.
  ClaimLineReference = Data.define(
    :claim_identifier,
    :patient_identifier,
    :provider_identifier,
    :procedure_code,
    :procedure_display,
    :serviced_date,
    :billed_amount,
    :currency,
    :sequence,
    :amount_error
  ) do
    def initialize(amount_error: nil, **rest)
      super(amount_error: amount_error, **rest)
    end
  end

  # Resolved Medicaid rules for one member. Computed in memory, never persisted.
  MedicaidRuleSet = Data.define(
    :renewal_cycle_months,
    :retroactive_window_months,
    :work_requirement,
    :exemption_needs_confirmation,
    :reasons
  ) do
    def initialize(reasons:, **rest)
      super(reasons: reasons.map { |reason| reason.dup.freeze }.freeze, **rest)
    end
  end

  # Retroactive coverage window for one application. Computed in memory,
  # never persisted.
  RetroactiveWindow = Data.define(
    :earliest_covered_date,
    :window_months,
    :status,
    :reasons
  ) do
    def initialize(reasons:, **rest)
      super(reasons: reasons.map { |reason| reason.dup.freeze }.freeze, **rest)
    end
  end

  # Computed in memory, never persisted.
  SnfQualifyingStay = Data.define(
    :status,
    :inpatient_days,
    :days_since_discharge,
    :reasons
  ) do
    def initialize(reasons:, **rest)
      super(reasons: reasons.map { |reason| reason.dup.freeze }.freeze, **rest)
    end
  end

  # Computed in memory, never persisted.
  SnfBenefitDay = Data.define(
    :status,
    :day_number,
    :phase,
    :reasons
  ) do
    def initialize(reasons:, **rest)
      super(reasons: reasons.map { |reason| reason.dup.freeze }.freeze, **rest)
    end
  end

  # Answer to one PRC coverage confirmation (corvid#963). Computed in
  # memory, never persisted; CoverageConfirmation is the audit row. answer
  # is :covered, :pending, :not_covered or :could_not_determine and reason
  # is a code. authorization_number is present only for :covered, and
  # :covered always carries one, so the number never leaves the program
  # with any other answer.
  CoverageConfirmationResult = Data.define(:answer, :reason, :authorization_number) do
    def initialize(answer:, reason:, authorization_number: nil)
      unless %i[covered pending not_covered could_not_determine].include?(answer)
        raise ArgumentError, "unknown coverage confirmation answer"
      end
      raise ArgumentError, "reason must be a Symbol" unless reason.is_a?(Symbol)
      number_present = authorization_number.is_a?(String) && !authorization_number.strip.empty?
      if (answer == :covered) != number_present || (answer != :covered && !authorization_number.nil?)
        raise ArgumentError, "authorization_number is present only when covered"
      end

      super
    end
  end
end
