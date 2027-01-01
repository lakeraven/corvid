# frozen_string_literal: true

require "corvid/adapters/unsupported_operation"

module Corvid
  module Adapters
    module Ports
      # Patient, practitioner, referral, site, care team, clinical and eligibility reads and writes against the EHR.
      module Ehr
        OPERATIONS = %i[
          find_patient
          search_patients
          find_practitioner
          search_practitioners
          find_referral
          create_referral
          update_referral
          list_referrals
          get_site_params
          get_care_team
          get_conditions
          get_medications
          get_coverages
          list_claims
          verify_eligibility
          verify_tribal_enrollment
          verify_identity_documents
          verify_residency
        ].freeze

        def self.port_name
          :ehr
        end

        # ----------------------------------------------------------------------
        # Patient
        # ----------------------------------------------------------------------

        # Find a patient by opaque token. Returns a PatientReference or nil.
        def find_patient(patient_identifier)
          raise UnsupportedOperation.new("#{self.class}#find_patient not implemented", port: :ehr, operation: :find_patient)
        end

        # Search patients by name or other criteria.
        # Returns an Array of PatientReference, or nil when the source did
        # not answer. nil means unknown. [] means the source answered "none".
        def search_patients(query)
          raise UnsupportedOperation.new("#{self.class}#search_patients not implemented", port: :ehr, operation: :search_patients)
        end

        # ----------------------------------------------------------------------
        # Practitioner
        # ----------------------------------------------------------------------

        def find_practitioner(practitioner_identifier)
          raise UnsupportedOperation.new("#{self.class}#find_practitioner not implemented", port: :ehr, operation: :find_practitioner)
        end

        # Search practitioners by name or other criteria.
        # Returns an Array of PractitionerReference, or nil when the source
        # did not answer. nil means unknown. [] means the source answered "none".
        def search_practitioners(query)
          raise UnsupportedOperation.new("#{self.class}#search_practitioners not implemented", port: :ehr, operation: :search_practitioners)
        end

        # ----------------------------------------------------------------------
        # Referral / Service Request
        # ----------------------------------------------------------------------

        def find_referral(referral_identifier)
          raise UnsupportedOperation.new("#{self.class}#find_referral not implemented", port: :ehr, operation: :find_referral)
        end

        # Create a new referral in the EHR/vault. Returns a new opaque token.
        def create_referral(patient_identifier, params)
          raise UnsupportedOperation.new("#{self.class}#create_referral not implemented", port: :ehr, operation: :create_referral)
        end

        # Contract for an adapter that implements this method: return exactly
        # true only when the EHR confirmed the write, return false or nil when
        # the write could not be confirmed, raise Corvid::AdapterError::Permanent
        # for a write that will never be accepted, and raise
        # Corvid::AdapterError::Transient for a retryable failure. This base
        # method raises NotImplementedError.
        def update_referral(referral_identifier, params)
          raise UnsupportedOperation.new("#{self.class}#update_referral not implemented", port: :ehr, operation: :update_referral)
        end

        # Returns an Array of ReferralReference, or nil when the source did
        # not answer. nil means unknown. [] means the source answered "none".
        def list_referrals(patient_identifier)
          raise UnsupportedOperation.new("#{self.class}#list_referrals not implemented", port: :ehr, operation: :list_referrals)
        end

        # ----------------------------------------------------------------------
        # Site parameters
        # ----------------------------------------------------------------------

        def get_site_params
          raise UnsupportedOperation.new("#{self.class}#get_site_params not implemented", port: :ehr, operation: :get_site_params)
        end

        # ----------------------------------------------------------------------
        # Care team
        # ----------------------------------------------------------------------

        # Returns an Array of CareTeamMemberReference, or nil when the source
        # did not answer. nil means unknown. [] means the source answered "none".
        def get_care_team(patient_identifier)
          raise UnsupportedOperation.new("#{self.class}#get_care_team not implemented", port: :ehr, operation: :get_care_team)
        end

        # ----------------------------------------------------------------------
        # Clinical reads.
        # Elements are ConditionReference / MedicationReference.
        # nil means unknown (the source did not answer). Adapters that cannot
        # read these return nil. [] means the source answered "none".
        # In memory only — never persist or log (ADR 0003).
        # ----------------------------------------------------------------------

        def get_conditions(patient_identifier)
          nil
        end

        def get_medications(patient_identifier)
          nil
        end

        # Returns an Array of coverage Hashes. [] means the source
        # answered "none". Each row includes :as_of, when the source
        # produced that answer: a Time or ActiveSupport::TimeWithZone,
        # or nil. nil means the source did not say. That is unknown,
        # never the current time. :as_of is not verified_at, which is
        # when a check ran.
        def get_coverages(patient_identifier)
          []
        end

        # Read purchased/referred-care billed line items for a patient from
        # stock FHIR `Claim` (or `ExplanationOfBenefit`) resources.
        # Returns an Array of ClaimLineReference, or nil when the source did
        # not answer. nil means unknown, as with get_conditions and
        # get_medications. Adapters that cannot read claims return nil.
        # [] means the source answered "none". In memory only — never persist
        # or log (ADR 0003).
        def list_claims(patient_identifier)
          nil
        end

        # ----------------------------------------------------------------------
        # Eligibility
        # ----------------------------------------------------------------------

        # Verify enrollment for a patient against a coverage type.
        #
        # Returns a Hash with symbol key :eligible set to exactly true or
        # false when the payer answered. Returns nil, or a Hash without a
        # boolean :eligible, when the answer could not be determined.
        # The result may carry coverage_start, coverage_end, and
        # renewal_date as Date or nil. Any other type makes the answer
        # unreadable. Callers treat anything else as undetermined, never
        # as no coverage (42 CFR 136.61).
        #
        # An answer Hash includes :as_of, when the source produced it:
        # a Time or ActiveSupport::TimeWithZone, or nil. nil means the
        # source did not say. That is unknown, never the current time.
        # :as_of is not verified_at, which is when a check ran.
        #
        # A nil, empty, or whitespace-only resource_type returns nil
        # (undetermined) and never selects a coverage. Every matching
        # Coverage counts: any active in-period match is eligible; no
        # match, or an unreadable source with none covering, is nil.
        # nil is no answer, never not enrolled. Absence never verifies
        # (42 CFR 136.61).
        def verify_eligibility(patient_identifier, resource_type)
          raise UnsupportedOperation.new("#{self.class}#verify_eligibility not implemented", port: :ehr, operation: :verify_eligibility)
        end

        # ----------------------------------------------------------------------
        # Enrollment verification (for PRC eligibility checklist)
        # ----------------------------------------------------------------------

        # Returns { enrolled: true|false|nil, membership_number: str|nil,
        #           tribe_name: str|nil, tribe_code: str|nil,
        #           member_status: str|nil,
        #           blood_quantum: { display: String, decimal: Float|nil }|nil,
        #           confidence: :verified|:stale|:unavailable,
        #           verified_at: datetime }
        #
        # `enrolled` is nil when the source is unreachable or the record is
        # unknown. true and false are answers from the source.
        #
        # `blood_quantum` is nil when the source has none. `display` is the
        # source text (for example "1/4" or "0.25"). `decimal` is that value
        # as a Float when it parses as a Rational, and nil when it does not.
        #
        # `tribe_code` lets eligibility services compare the enrollee's tribe
        # against a facility's contracted tribe (preventing wrong-tribe false
        # positives). `confidence` reflects how fresh the underlying data is —
        # `:verified` is canonical; `:stale` means the source returned data
        # but flagged it as out-of-date; `:unavailable` means the source could
        # not be reached. A missing or unrecognized confidence is also
        # `:unavailable`, not `:verified`. Consumers must treat anything other
        # than :verified/:stale as not verified.
        def verify_tribal_enrollment(patient_identifier)
          raise UnsupportedOperation.new("#{self.class}#verify_tribal_enrollment not implemented", port: :ehr, operation: :verify_tribal_enrollment)
        end

        # Returns { ssn_present: bool, dob_present: bool,
        #           birthplace_present: bool, verified_at: datetime }
        def verify_identity_documents(patient_identifier)
          raise UnsupportedOperation.new("#{self.class}#verify_identity_documents not implemented", port: :ehr, operation: :verify_identity_documents)
        end

        # Returns { on_reservation: bool, address: str|nil,
        #           service_area: str|nil, verified_at: datetime }
        def verify_residency(patient_identifier)
          raise UnsupportedOperation.new("#{self.class}#verify_residency not implemented", port: :ehr, operation: :verify_residency)
        end
      end
    end
  end
end
