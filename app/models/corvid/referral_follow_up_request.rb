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
  # is refused, never cast or stripped into validity). Three rules follow:
  #
  # - submitted_at must be given as a Time, TimeWithZone or DateTime (never a
  #   String, Date, number or boolean), no earlier than SUBMITTED_AT_FLOOR and
  #   no later than FUTURE_TOLERANCE past the server clock.
  # - Every String attribute is validated on its value before type cast, so an
  #   Integer or Symbol is refused rather than cast to a String.
  # - facility_identifier must be a well-formed identifier equal to the
  #   referral's facility. A referral with no usable facility is reported as
  #   :referral_facility_undetermined (could not determine), whatever the
  #   request carries; two well-formed facilities that differ are reported as
  #   :referral_facility_mismatch (determined no). Absence of data never matches.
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

    # Earliest submitted_at accepted; anything earlier is a mistyped date.
    SUBMITTED_AT_FLOOR = Time.utc(2000, 1, 1).freeze
    # Allowed clock skew ahead of the server; anything later is a mistyped date.
    FUTURE_TOLERANCE = 5.minutes
    # The only raw values submitted_at may be assigned. A Date has no time of
    # day, and a String or number would be cast by guessing.
    TIME_TYPES = [ ::Time, ::ActiveSupport::TimeWithZone, ::DateTime ].freeze

    SERVICE_CODES_RANGE = (1..25)
    DIAGNOSIS_CODES_RANGE = (1..12)

    IDENTIFIER_ATTRIBUTES = %i[requesting_provider_identifier entered_by_identifier].freeze
    TOKEN_ATTRIBUTES = %i[service_codes_token diagnosis_codes_token].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"

    validates :submitted_at, presence: true
    validate :submitted_at_time_in_range
    validate :source_and_urgency_listed
    validate :identifiers_well_formed
    validate :tenant_identifier_well_formed
    validate :facility_matches_referral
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

    # TenantScoped's presence check calls String#blank?, which raises on invalid
    # UTF-8; report such a tenant as blank here, and :invalid below, instead.
    def read_attribute_for_validation(attr)
      value = super
      return nil if attr.to_sym == :tenant_identifier && value.is_a?(::String) && !value.valid_encoding?

      value
    end

    private

    def raw(attr) = read_attribute_before_type_cast(attr)

    # nil is left to the presence check.
    def submitted_at_time_in_range
      value = raw(:submitted_at)
      return if value.nil?
      return errors.add(:submitted_at, "is not a valid time") unless TIME_TYPES.any? { |type| value.is_a?(type) }

      if value < SUBMITTED_AT_FLOOR
        errors.add(:submitted_at, "is too early to be a follow-up request")
      elsif value > Time.current + FUTURE_TOLERANCE
        errors.add(:submitted_at, "cannot be in the future")
      end
    end

    # Checked on the raw value, so a Symbol is not cast into the list.
    def source_and_urgency_listed
      errors.add(:source, :inclusion) unless SOURCES.include?(raw(:source))
      errors.add(:urgency, :inclusion) unless URGENCIES.include?(raw(:urgency))
    end

    # Three independent outcomes; a missing referral facility never matches.
    def facility_matches_referral
      value = raw(:facility_identifier)
      expected = prc_referral&.facility_identifier
      identifier_well_formed(:facility_identifier, value)
      unless self.class.identifier?(expected)
        return errors.add(:facility_identifier, :referral_facility_undetermined,
                          message: "could not be determined: the referral has no usable facility")
      end
      return unless self.class.identifier?(value) && value != expected

      errors.add(:facility_identifier, :referral_facility_mismatch, message: "does not match the referral's facility")
    end

    def identifiers_well_formed
      IDENTIFIER_ATTRIBUTES.each { |attr| identifier_well_formed(attr, raw(attr)) }
    end

    def tenant_identifier_well_formed
      identifier_well_formed(:tenant_identifier, raw(:tenant_identifier))
    end

    def identifier_well_formed(attr, value)
      if !value.is_a?(::String) || (value.valid_encoding? && value.strip.empty?)
        errors.add(attr, :blank)
      elsif !self.class.identifier?(value)
        errors.add(attr, :invalid)
      end
    end

    def tokens_well_formed
      TOKEN_ATTRIBUTES.each do |attr|
        errors.add(attr, "must be a vault token") unless self.class.vault_token?(raw(attr))
      end
    end

    def prc_referral_in_same_tenant
      tenant = raw(:tenant_identifier)
      return unless prc_referral && self.class.identifier?(tenant)
      return if prc_referral.tenant_identifier == tenant

      errors.add(:prc_referral, "must belong to the same tenant")
    end
  end
end
