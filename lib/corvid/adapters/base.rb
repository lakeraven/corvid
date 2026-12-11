# frozen_string_literal: true

module Corvid
  module Adapters
    # Abstract adapter interface — the contract between the Corvid engine and
    # any EHR/vault backend. The adapter is the *only* way Corvid touches PHI:
    # all identity, clinical, and free-text data flows through this interface.
    #
    # Per ADR 0003, the adapter is also Corvid's vault: free text is stored
    # via store_text/fetch_text and retrieved via dereference for in-memory
    # display. Corvid never persists PHI in its own tables.
    #
    # Built-in implementations:
    #   MockAdapter — in-memory dev/test (NOT a security boundary)
    #   FhirAdapter — generic FHIR R4 client
    #
    # Vendor adapters (e.g. RPMS, IRIS, Clearinghouse) live in private repos.
    class Base
      # ----------------------------------------------------------------------
      # Patient
      # ----------------------------------------------------------------------

      # Find a patient by opaque token. Returns a PatientReference or nil.
      def find_patient(patient_identifier)
        raise NotImplementedError, "#{self.class}#find_patient not implemented"
      end

      # Search patients by name or other criteria.
      # Returns an Array of PatientReference, or nil when the source did
      # not answer. nil means unknown. [] means the source answered "none".
      def search_patients(query)
        raise NotImplementedError, "#{self.class}#search_patients not implemented"
      end

      # ----------------------------------------------------------------------
      # Practitioner
      # ----------------------------------------------------------------------

      def find_practitioner(practitioner_identifier)
        raise NotImplementedError, "#{self.class}#find_practitioner not implemented"
      end

      # Search practitioners by name or other criteria.
      # Returns an Array of PractitionerReference, or nil when the source
      # did not answer. nil means unknown. [] means the source answered "none".
      def search_practitioners(query)
        raise NotImplementedError, "#{self.class}#search_practitioners not implemented"
      end

      # ----------------------------------------------------------------------
      # Referral / Service Request
      # ----------------------------------------------------------------------

      def find_referral(referral_identifier)
        raise NotImplementedError, "#{self.class}#find_referral not implemented"
      end

      # Create a new referral in the EHR/vault. Returns a new opaque token.
      def create_referral(patient_identifier, params)
        raise NotImplementedError, "#{self.class}#create_referral not implemented"
      end

      # Contract for an adapter that implements this method: return exactly
      # true only when the EHR confirmed the write, return false or nil when
      # the write could not be confirmed, raise Corvid::AdapterError::Permanent
      # for a write that will never be accepted, and raise
      # Corvid::AdapterError::Transient for a retryable failure. This base
      # method raises NotImplementedError.
      def update_referral(referral_identifier, params)
        raise NotImplementedError, "#{self.class}#update_referral not implemented"
      end

      # Returns an Array of ReferralReference, or nil when the source did
      # not answer. nil means unknown. [] means the source answered "none".
      def list_referrals(patient_identifier)
        raise NotImplementedError, "#{self.class}#list_referrals not implemented"
      end

      # ----------------------------------------------------------------------
      # Vault: free-text storage and dereference (ADR 0003)
      # ----------------------------------------------------------------------

      # Store free text in the vault, return an opaque token (e.g. nt_01HK8B...).
      # +kind+ is a symbol like :note, :rationale, :reason, :conditions.
      def store_text(case_token:, kind:, text:)
        raise NotImplementedError, "#{self.class}#store_text not implemented"
      end

      # Retrieve text by token. Returns a string or nil.
      def fetch_text(text_token)
        raise NotImplementedError, "#{self.class}#fetch_text not implemented"
      end

      # Dereference a single token to its underlying record.
      # Returns a hash of PHI for in-memory display use.
      def dereference(token)
        raise NotImplementedError, "#{self.class}#dereference not implemented"
      end

      # Batch dereference. Returns { token => record_hash }.
      def dereference_many(tokens)
        raise NotImplementedError, "#{self.class}#dereference_many not implemented"
      end

      # ----------------------------------------------------------------------
      # Budget
      # ----------------------------------------------------------------------

      def get_budget_summary(facility_identifier: nil)
        raise NotImplementedError, "#{self.class}#get_budget_summary not implemented"
      end

      def create_obligation(referral_identifier, amount, params = {})
        raise NotImplementedError, "#{self.class}#create_obligation not implemented"
      end

      # Reporting reads default to empty/zero so adapters that don't support
      # reporting degrade gracefully.
      def get_obligation_summary(fiscal_year: nil)
        {}
      end

      def get_outstanding_obligations(fiscal_year: nil)
        []
      end

      def get_obligations(fiscal_year: nil)
        []
      end

      def release_obligation(obligation_id)
        raise NotImplementedError, "#{self.class}#release_obligation not implemented"
      end

      def get_obligation(obligation_id)
        nil
      end

      def get_obligation_by_referral(referral_identifier)
        nil
      end

      def record_payment(obligation_id:, amount:, payment_date: nil, check_number: nil, vendor_id: nil)
        raise NotImplementedError, "#{self.class}#record_payment not implemented"
      end

      def get_payments(obligation_id:)
        []
      end

      def update_obligation_status(obligation_id, status:)
        raise NotImplementedError, "#{self.class}#update_obligation_status not implemented"
      end

      # ----------------------------------------------------------------------
      # Site parameters
      # ----------------------------------------------------------------------

      def get_site_params
        raise NotImplementedError, "#{self.class}#get_site_params not implemented"
      end

      # ----------------------------------------------------------------------
      # Care team
      # ----------------------------------------------------------------------

      # Returns an Array of CareTeamMemberReference, or nil when the source
      # did not answer. nil means unknown. [] means the source answered "none".
      def get_care_team(patient_identifier)
        raise NotImplementedError, "#{self.class}#get_care_team not implemented"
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
      # (undetermined) and never selects a coverage. A real resource
      # type returns its matching coverage. Absence never verifies
      # (42 CFR 136.61).
      def verify_eligibility(patient_identifier, resource_type)
        raise NotImplementedError, "#{self.class}#verify_eligibility not implemented"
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
        raise NotImplementedError, "#{self.class}#verify_tribal_enrollment not implemented"
      end

      # Returns { ssn_present: bool, dob_present: bool,
      #           birthplace_present: bool, verified_at: datetime }
      def verify_identity_documents(patient_identifier)
        raise NotImplementedError, "#{self.class}#verify_identity_documents not implemented"
      end

      # Returns { on_reservation: bool, address: str|nil,
      #           service_area: str|nil, verified_at: datetime }
      def verify_residency(patient_identifier)
        raise NotImplementedError, "#{self.class}#verify_residency not implemented"
      end

      # ----------------------------------------------------------------------
      # Billing / EDI (clearinghouse adapter contract)
      # ----------------------------------------------------------------------

      # Submit an 837P/I/D claim. Returns { claim_identifier: str, status: str }
      def submit_claim(claim_data)
        raise NotImplementedError, "#{self.class}#submit_claim not implemented"
      end

      # Check claim status (276/277). Returns { status: str, paid_amount: decimal,
      #   adjustment_amount: decimal, paid_date: date }
      # Optional keys: rejection_reason_token (vault token for a front-end
      # rejection reason) and denial_reason_codes (array of CARC/RARC codes,
      # e.g. ["CO-97"]).
      def check_claim_status(claim_identifier)
        raise NotImplementedError, "#{self.class}#check_claim_status not implemented"
      end

      # Fetch remittances (835 ERA). Returns array of remittance hashes:
      #   { remittance_identifier:, payer_name:, payment_date:, total_paid:,
      #     line_items: [ { claim_identifier:, paid_amount:, adjustment_amount:,
      #                     patient_responsibility:, status:, adjustment_codes: } ] }
      # A line item with status "denied" is an adjudicated denial; its
      # adjustment_codes are CARC/RARC codes. Apply with Corvid::RemittanceProcessor.
      def fetch_remittances(date_range: nil)
        raise NotImplementedError, "#{self.class}#fetch_remittances not implemented"
      end

      # Eligibility for one service type on a date of service (X12 271).
      #
      # Returns a Corvid::Rcm::EligibilityResponse.
      # `active` true: the payer determined the patient has active coverage
      # for that service type on that date, and the date of service falls
      # inside every stated plan, eligibility, and policy window.
      # `active` false: the payer determined coverage is inactive. That is an
      # explicit inactive status with no counted dates, or with counted dates
      # that exclude the date of service.
      # `active` nil: the check could not determine coverage. `determination`
      # is :could_not_determine and `reason` names why — a rejected or
      # unreadable 271, a pending or conflicting status (including an inactive
      # status whose counted dates still cover the date of service), dates
      # that do not confirm the date of service, no subscriber, an ambiguous
      # subscriber, an unrecognized date, a service type the response does
      # not confirm, a blank request, a date of service that is not a Date,
      # no response, or a timeout. Could not determine is a different answer
      # from determined inactive. A missing 271 stays undetermined.
      #
      # Amounts are set only when `active` is true. Otherwise copay,
      # deductible, coinsurance, and oop_max are nil, `service_type_details`
      # is empty, and `benefits` is empty.
      def check_eligibility(patient_identifier:, payer_identifier:, service_type_code:, date_of_service:)
        raise NotImplementedError, "#{self.class}#check_eligibility not implemented"
      end

      # Detailed eligibility check (270/271). Returns coverage details hash.
      def check_eligibility_detailed(patient_identifier, payer_identifier)
        raise NotImplementedError, "#{self.class}#check_eligibility_detailed not implemented"
      end

      # Search payer directory. Returns array of payer hashes.
      def search_payers(query)
        raise NotImplementedError, "#{self.class}#search_payers not implemented"
      end

      # Process a payment. Returns { payment_identifier: str, status: str }
      def process_payment(amount_cents:, patient_identifier:, description:)
        raise NotImplementedError, "#{self.class}#process_payment not implemented"
      end

      # Refund a payment. Returns { refund_identifier: str, status: str }
      def refund_payment(payment_identifier)
        raise NotImplementedError, "#{self.class}#refund_payment not implemented"
      end

      # Missing or unrecognized confidence is not :verified.
      TRIBAL_CONFIDENCE_VALUES = %i[verified stale unavailable].freeze

      private

      # Canonical blood-quantum hash. nil stays nil. Strings keep their
      # display text; numerics display via their usual decimal spelling.
      def normalize_blood_quantum(value)
        scalar = unwrap_blood_quantum(value)
        return nil if scalar.nil?

        case scalar
        when Numeric
          { display: blood_quantum_numeric_display(scalar), decimal: scalar.to_f }
        when String
          blood_quantum_from_string(scalar)
        end
      end

      # Allow-list: an exact documented Symbol, or its exact String spelling
      # (FHIR sends valueString). Anything else, including blank, other case
      # or padding, is :unavailable. Never raises.
      def normalize_tribal_confidence(value)
        return :unavailable unless value.is_a?(Symbol) || value.is_a?(String)

        symbol = value.to_sym
        TRIBAL_CONFIDENCE_VALUES.include?(symbol) ? symbol : :unavailable
      end

      def unwrap_blood_quantum(value)
        return value unless value.is_a?(Hash)

        %i[display fraction value blood_quantum decimal].each do |key|
          raw = value.key?(key) ? value[key] : value[key.to_s]
          return raw unless raw.nil?
        end

        nil
      end

      def blood_quantum_from_string(text)
        display = text.strip
        return nil if display.empty?

        { display: display, decimal: parse_blood_quantum_decimal(display) }
      end

      def parse_blood_quantum_decimal(display)
        Rational(display).to_f
      rescue ArgumentError, ZeroDivisionError
        nil
      end

      def blood_quantum_numeric_display(number)
        return number.to_s if number.is_a?(Integer) || number.is_a?(Float)

        number.to_f.to_s
      end
    end
  end
end
