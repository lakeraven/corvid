# frozen_string_literal: true

module Corvid
  # A treating provider's request for more care against an existing PRC
  # referral (corvid#960): recommended services, diagnosis codes, urgency and
  # vault tokens for supporting records, entered by staff. Codes and tokens
  # only, so the table adds no free-text PHI surface (ADR 0003).
  #
  # Append-only: a recorded request is never edited or deleted. Recording a
  # request never changes the referral.
  #
  # Every field fails closed. The code and token lists must be Arrays of
  # Strings as given: a String, nil, a Symbol or an Integer is refused rather
  # than cast, and surrounding whitespace is not stripped into validity.
  # A Corvid reference token (patient, practitioner or referral) is not a
  # record and is refused as a record token.
  class ReferralFollowUpRequest < ::ActiveRecord::Base
    self.table_name = "corvid_referral_follow_up_requests"

    include TenantScoped

    # Same sets as the corvid_follow_up_requests_*_check constraints (ADR 0002).
    # Only staff entry in this slice; a FHIR Task source is not accepted yet.
    SOURCES = %w[staff_entry].freeze
    URGENCIES = %w[routine urgent asap stat].freeze

    # CPT (five digits, or four digits then F, T or U) or HCPCS Level II
    # (a letter A-V then four digits). Shape only; no free text.
    SERVICE_CODE = /\A(\d{4}[0-9FTU]|[A-V]\d{4})\z/
    DIAGNOSIS_CODE = Corvid::Rcm::ScrubChecks::ICD10_CM_CODE
    # A vault token: a two-letter lowercase prefix, an underscore, then 1-61
    # alphanumerics.
    RECORD_TOKEN = /\A[a-z]{2}_[A-Za-z0-9]{1,61}\z/
    # Corvid reference tokens (Corvid::FhirReference::CORVID_TOKEN_TYPES)
    # point at a patient, practitioner or referral, not a record.
    REFERENCE_TOKEN_PREFIXES = %w[pt pr rf].freeze

    SERVICE_CODES_RANGE = (1..25)
    DIAGNOSIS_CODES_RANGE = (1..12)
    RECORD_TOKENS_RANGE = (0..50)

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    validates :source, inclusion: { in: SOURCES }
    validates :urgency, inclusion: { in: URGENCIES }
    validates :submitted_at, presence: true
    validate :identifiers_present
    validate :prc_referral_in_same_tenant
    validate :service_codes_well_formed
    validate :diagnosis_codes_well_formed
    validate :record_tokens_well_formed

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    class << self
      def service_code?(value)
        value.is_a?(::String) && SERVICE_CODE.match?(value)
      end

      def diagnosis_code?(value)
        value.is_a?(::String) && DIAGNOSIS_CODE.match?(value)
      end

      # Well-formed and not a patient, practitioner or referral reference.
      def record_token?(value)
        value.is_a?(::String) && RECORD_TOKEN.match?(value) &&
          !REFERENCE_TOKEN_PREFIXES.include?(value[0, 2])
      end

      # An Array of the given size whose every entry passes the predicate.
      def valid_list?(value, range, &predicate)
        value.is_a?(::Array) && range.cover?(value.size) && value.all?(&predicate)
      end
    end

    private

    def identifiers_present
      %i[requesting_provider_identifier entered_by_identifier].each do |attr|
        value = public_send(attr)
        errors.add(attr, :blank) unless value.is_a?(::String) && value.strip.present?
      end
    end

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end

    def service_codes_well_formed
      validate_list(:service_codes, SERVICE_CODES_RANGE) { |code| self.class.service_code?(code) }
    end

    def diagnosis_codes_well_formed
      validate_list(:diagnosis_codes, DIAGNOSIS_CODES_RANGE) { |code| self.class.diagnosis_code?(code) }
    end

    def record_tokens_well_formed
      validate_list(:record_tokens, RECORD_TOKENS_RANGE) { |token| self.class.record_token?(token) }
    end

    # A value assigned by the caller is checked as given, before the array
    # cast turns an Integer or Symbol into a String.
    def validate_list(attr, range, &predicate)
      name = attr.to_s
      raw = attribute_came_from_user?(name) ? read_attribute_before_type_cast(name) : read_attribute(name)
      return if self.class.valid_list?(raw, range, &predicate)

      errors.add(attr, "must be #{range.min} to #{range.max} well-formed entries")
    end
  end
end
