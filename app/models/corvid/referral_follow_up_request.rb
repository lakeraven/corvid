# frozen_string_literal: true

module Corvid
  # A treating provider's request for more care against an existing PRC
  # referral (corvid#960): recommended services, diagnosis codes and urgency,
  # entered by staff. The code lists are vaulted and only their tokens are
  # kept, so no column holds a diagnosis, a service code or free text
  # (ADR 0003 §1, like corvid_claim_submissions.diagnosis_codes_token).
  #
  # Append-only: a recorded request is never edited or deleted. Recording a
  # request never changes the referral.
  #
  # Every field fails closed. Identifiers are bounded tokens, not free text,
  # and code tokens must be well-formed vault tokens; a value is checked as
  # given (a non-String, surrounding whitespace, a NUL byte or invalid UTF-8
  # is refused, never cast or stripped into validity).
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
    # A provider, staff or referral identifier: letters, digits, dot,
    # underscore and hyphen, 1 to 64 characters.
    IDENTIFIER = /\A[A-Za-z0-9._-]{1,64}\z/
    # A vault token (ADR 0003 §4): a lowercase type prefix of two to four
    # letters, an underscore, then an opaque body of 1-128 letters, digits
    # and hyphens.
    VAULT_TOKEN = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/

    SERVICE_CODES_RANGE = (1..25)
    DIAGNOSIS_CODES_RANGE = (1..12)

    IDENTIFIER_ATTRIBUTES = %i[requesting_provider_identifier entered_by_identifier].freeze
    TOKEN_ATTRIBUTES = %i[service_codes_token diagnosis_codes_token].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    validates :source, inclusion: { in: SOURCES }
    validates :urgency, inclusion: { in: URGENCIES }
    validates :submitted_at, presence: true
    validate :identifiers_well_formed
    validate :tokens_well_formed
    validate :prc_referral_in_same_tenant

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    class << self
      # A String in valid encoding that the pattern matches whole. The
      # encoding is checked first: matching invalid UTF-8 raises.
      def matches?(pattern, value)
        value.is_a?(::String) && value.valid_encoding? && pattern.match?(value)
      end

      def identifier?(value) = matches?(IDENTIFIER, value)
      def vault_token?(value) = matches?(VAULT_TOKEN, value)
      def service_code?(value) = matches?(SERVICE_CODE, value)
      def diagnosis_code?(value) = matches?(DIAGNOSIS_CODE, value)

      # An Array of the given size whose every entry passes the predicate.
      def valid_list?(value, range, &predicate)
        value.is_a?(::Array) && range.cover?(value.size) && value.all?(&predicate)
      end
    end

    private

    def identifiers_well_formed
      IDENTIFIER_ATTRIBUTES.each do |attr|
        value = public_send(attr)
        if !value.is_a?(::String) || (value.valid_encoding? && value.strip.empty?)
          errors.add(attr, :blank)
        elsif !self.class.identifier?(value)
          errors.add(attr, :invalid)
        end
      end
    end

    def tokens_well_formed
      TOKEN_ATTRIBUTES.each do |attr|
        errors.add(attr, "must be a vault token") unless self.class.vault_token?(public_send(attr))
      end
    end

    def prc_referral_in_same_tenant
      return unless prc_referral && tenant_identifier
      return if prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end
  end
end
