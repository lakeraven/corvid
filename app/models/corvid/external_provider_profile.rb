# frozen_string_literal: true

module Corvid
  # An external provider (an outside specialist) known to a tenant through a
  # federated OIDC identity (corvid#921). It is a principal of its own,
  # separate from staff and patients: it is not a practitioner or a patient
  # and none of their lookups return it.
  #
  # The row holds identity only: the tenant, the identity provider's issuer
  # and the subject that issuer assigned. No names or other free text are
  # stored (ADR 0003). A profile grants no access by itself; what an external
  # provider may see is decided elsewhere.
  #
  # Mapping is by issuer and subject together, compared exactly: no case
  # folding, no trailing-slash or whitespace normalisation, and never by
  # subject alone, since two issuers may assign the same subject.
  #
  # Tenant, issuer and subject are validated on the value as given, before
  # type casting, so an Integer, Symbol or Array is refused rather than
  # turned into a String. An issuer is an https URL of at most 255 characters
  # with no whitespace, query or fragment. A subject is 1 to 255 characters.
  # All three must consist only of printable ASCII (0x20..0x7E), so control
  # characters, invalid UTF-8, binary strings with high bytes, non-ASCII
  # letters and Unicode spaces (U+00A0, U+200B) are refused, and none may be
  # padded with whitespace. The ASCII check runs before any other string
  # operation, so a malformed value never raises.
  #
  # Like every TenantScoped model (ADR 0002), building a profile outside a
  # tenant context raises. A tenant_identifier that is blank, whitespace-only,
  # padded with whitespace or not printable ASCII is invalid.
  #
  # resolve fails closed. It says :found with the profile, :no_profile when a
  # well-formed identity has no profile in that tenant, or
  # :could_not_determine when the tenant, issuer or subject is malformed.
  class ExternalProviderProfile < ::ActiveRecord::Base
    self.table_name = "corvid_external_provider_profiles"

    include TenantScoped

    MAX_LENGTH = 255
    ISSUER_FORMAT = %r{\Ahttps://[^\s?#]+\z}
    CONTROL_CHARACTER = /[[:cntrl:]]/
    PRINTABLE_ASCII = /\A[\x20-\x7E]*\z/

    # The outcome of resolve. profile is set only when outcome is :found;
    # reason is set only when it is not.
    Resolution = Data.define(:outcome, :profile, :reason) do
      def found?
        outcome == :found
      end
    end

    validate :tenant_identifier_well_formed
    validate :identity_issuer_well_formed
    validate :identity_subject_well_formed
    # Checked only once tenant, issuer and subject are well formed, so a
    # malformed value (a NUL byte, say) is a validation error and never a query.
    validates :identity_subject,
              uniqueness: { scope: %i[tenant_identifier identity_issuer], case_sensitive: true },
              if: :identity_well_formed?

    class << self
      def well_formed_issuer?(value)
        printable_ascii?(value) && value.length <= MAX_LENGTH && value == value.strip &&
          !CONTROL_CHARACTER.match?(value) && ISSUER_FORMAT.match?(value)
      end

      def well_formed_subject?(value)
        printable_ascii?(value) && value.length.between?(1, MAX_LENGTH) && value == value.strip &&
          !CONTROL_CHARACTER.match?(value)
      end

      def well_formed_tenant?(value)
        printable_ascii?(value) && !value.strip.empty? && value == value.strip && !CONTROL_CHARACTER.match?(value)
      end

      # Maps (issuer, subject) to a profile in the given tenant. The tenant is
      # explicit: TenantContext is neither read nor changed.
      def resolve(tenant_identifier:, issuer:, subject:)
        return could_not_determine(:missing_tenant) unless well_formed_tenant?(tenant_identifier)
        return could_not_determine(:invalid_issuer) unless well_formed_issuer?(issuer)
        return could_not_determine(:invalid_subject) unless well_formed_subject?(subject)

        profile = unscoped.where(
          tenant_identifier: tenant_identifier, identity_issuer: issuer, identity_subject: subject
        ).first
        return Resolution.new(outcome: :found, profile: profile, reason: nil) if profile

        Resolution.new(outcome: :no_profile, profile: nil, reason: :no_matching_profile)
      end

      private

      # ascii_only? never raises, even on invalid bytes, so the regex runs
      # only on a string that is safe to match.
      def printable_ascii?(value)
        value.is_a?(String) && value.ascii_only? && PRINTABLE_ASCII.match?(value)
      end

      def could_not_determine(reason)
        Resolution.new(outcome: :could_not_determine, profile: nil, reason: reason)
      end
    end

    # TenantScoped's presence validation calls blank?, whose regex raises on
    # invalid UTF-8. Such a string is handed to validators as its bytes, so it
    # is never blank and the well-formedness check above reports it invalid.
    def read_attribute_for_validation(attribute)
      value = super
      value.is_a?(String) && !value.valid_encoding? ? value.b : value
    end

    private

    def identity_well_formed?
      self.class.well_formed_tenant?(tenant_identifier_before_type_cast) &&
        self.class.well_formed_issuer?(identity_issuer_before_type_cast) &&
        self.class.well_formed_subject?(identity_subject_before_type_cast)
    end

    def tenant_identifier_well_formed
      return if self.class.well_formed_tenant?(tenant_identifier_before_type_cast)

      errors.add(:tenant_identifier, :invalid)
    end

    def identity_issuer_well_formed
      return if self.class.well_formed_issuer?(identity_issuer_before_type_cast)

      errors.add(:identity_issuer, :invalid)
    end

    def identity_subject_well_formed
      return if self.class.well_formed_subject?(identity_subject_before_type_cast)

      errors.add(:identity_subject, :invalid)
    end
  end
end
