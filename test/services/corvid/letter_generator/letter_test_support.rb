# frozen_string_literal: true

require "minitest/mock"

# Shared synthetic fixtures for Corvid::LetterGenerator tests. Every name,
# identifier and text below is invented. Fixtures are written under an
# explicit tenant block; generation is always called outside it.
module LetterTestSupport
  TENANT = "tenant-letters-a"
  OTHER_TENANT = "tenant-letters-b"
  FACILITY = "facility-letters-a"
  OTHER_FACILITY = "facility-letters-z"

  PATIENT_ID = "pt-letters-001"
  PATIENT_NAME = "Synthetic Member Alpha"
  PROVIDER_ID = "pr-letters-001"
  PROVIDER_NAME = "Dr. Synthetic Provider"
  REFERRAL_ID = "rf_letters_001"
  SERVICE = "Synthetic Cardiology Consult"
  AUTH_NUMBER = "AUTH-SYN-0001"
  ESTIMATED_COST = 12_345.67

  REASON = "SYNTHETIC DENIAL REASON ALPHA service available at a synthetic direct care site"
  INSTRUCTIONS = "SYNTHETIC APPEAL INSTRUCTIONS write to the synthetic appeals desk"
  CONDITIONS = [ "SYNTHETIC CONDITION ONE follow up within thirty days", "SYNTHETIC CONDITION TWO" ].freeze
  CITATION_TEXT = "SYNTHETIC CITATION TEXT FOR TESTS"

  COMMITTEE_DATE = Date.new(2026, 11, 20)
  APPEAL_DEADLINE = Date.new(2027, 1, 19)
  RENDERED_AT = Time.utc(2026, 12, 1, 12, 0, 0)

  PHI_STRINGS = [ PATIENT_NAME, PROVIDER_NAME, REASON, INSTRUCTIONS, *CONDITIONS ].freeze

  def self.filled_citation
    {
      "version" => 1,
      "status" => "filled",
      "cfr_sections" => [ "42 CFR 136.TEST" ],
      "retrieved_on" => "2026-12-01",
      "text" => CITATION_TEXT
    }
  end

  def fill_citation_blocks!
    Corvid.configure do |c|
      c.policy_template_overrides = {
        TENANT => {
          "citation_blocks" => {
            "prc_authorization_letter" => LetterTestSupport.filled_citation,
            "prc_denial_appeal_rights" => LetterTestSupport.filled_citation
          }
        }
      }
    end
  end

  def clear_citation_overrides!
    Corvid.configure { |c| c.policy_template_overrides = {} }
  end

  def adapter
    Corvid.adapter
  end

  # Seeds patient, practitioner and service request in the adapter, then
  # creates the case and referral under TENANT with the given status.
  def create_letter_referral(status:, into: adapter, tenant: TENANT, patient_id: PATIENT_ID,
                             patient_name: PATIENT_NAME, referral_id: REFERRAL_ID,
                             authorization_number: AUTH_NUMBER)
    into.add_patient(patient_id, display_name: patient_name, dob: Date.new(1980, 1, 1), sex: "F",
      ssn_last4: "0000")
    into.add_practitioner(PROVIDER_ID, display_name: PROVIDER_NAME, npi: "0000000000",
      specialty: "SYNTHETIC")
    into.add_referral(referral_id, patient_identifier: patient_id, status: status,
      service_requested: SERVICE, requesting_provider_identifier: PROVIDER_ID,
      estimated_cost: ESTIMATED_COST)

    referral = with_tenant(tenant) do
      kase = Corvid::Case.create!(patient_identifier: patient_id, facility_identifier: FACILITY)
      Corvid::PrcReferral.create!(
        case: kase,
        referral_identifier: referral_id,
        facility_identifier: FACILITY,
        estimated_cost: ESTIMATED_COST,
        authorization_number: authorization_number
      )
    end
    referral.update_columns(status: status)
    referral
  end

  def create_denied_review(referral, reason: REASON, instructions: INSTRUCTIONS,
                           committee_date: COMMITTEE_DATE, into: adapter, tenant: TENANT)
    rationale = into.store_text(case_token: "case-letters", kind: :rationale, text: reason)
    appeal = into.store_text(case_token: "case-letters", kind: :note, text: instructions)
    with_tenant(tenant) do
      Corvid::CommitteeReview.create!(
        prc_referral: referral,
        facility_identifier: FACILITY,
        committee_date: committee_date,
        decision: "denied",
        rationale_token: rationale,
        appeal_instructions_token: appeal,
        appeal_deadline: APPEAL_DEADLINE
      )
    end
  end

  def create_approved_review(referral, conditions: CONDITIONS, decision: "approved",
                             committee_date: COMMITTEE_DATE, into: adapter)
    token = conditions && into.store_text(case_token: "case-letters", kind: :conditions, text: conditions)
    with_tenant(TENANT) do
      Corvid::CommitteeReview.create!(
        prc_referral: referral,
        facility_identifier: FACILITY,
        committee_date: committee_date,
        decision: decision,
        approved_amount: 1_000,
        conditions_token: token
      )
    end
  end

  def generate_letter(referral:, type:, recipient: :provider, **overrides)
    args = { type: type, referral: referral, recipient: recipient, format: :html,
             tenant: TENANT, rendered_at: RENDERED_AT }.merge(overrides)
    Corvid::LetterGenerator.generate(**args)
  end

  def assert_no_phi(text, extra: [])
    (PHI_STRINGS + extra).each do |phi|
      refute_includes text.to_s, phi
    end
  end

  def assert_could_not_determine(&block)
    error = assert_raises(Corvid::LetterGenerator::CouldNotDetermineError, &block)
    assert_equal :could_not_determine, error.outcome
    assert_kind_of Corvid::LetterGenerator::Error, error
    assert_no_phi(error.message)
    error
  end

  def assert_determined_no(&block)
    error = assert_raises(Corvid::LetterGenerator::DeterminedNoError, &block)
    assert_equal :determined_no, error.outcome
    assert_kind_of Corvid::LetterGenerator::Error, error
    assert_no_phi(error.message)
    error
  end
end
