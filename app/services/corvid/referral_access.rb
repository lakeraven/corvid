# frozen_string_literal: true

module Corvid
  # corvid#86: fail-closed read of whether one grantee may see one PRC referral.
  #
  # Corvid::ReferralAccess.check does not issue grants. It does not cross
  # tenants: matching grants are read through the tenant default scope and
  # never unscoped. Without a tenant context the check raises
  # Corvid::MissingTenantContextError (ADR 0002), which is a refusal, never
  # a permit. Who may be granted access, and under which consent, is an
  # undecided policy question (corvid#86).
  #
  # The moment is always the server clock, captured once at the start of
  # the call, never a caller's, so an expired grant cannot be replayed and
  # a grant cannot be read before it existed. Permitted only when a grant
  # for that grantee and referral has no revoked_at and that moment is
  # strictly before expires_at. Otherwise the check denies. A denial's
  # summary is nil. A permitted summary is only the referral identifier
  # and status, re-read in the current tenant. The check writes nothing.
  class ReferralAccess
    Decision = Data.define(:permitted, :reason, :summary) do
      def permitted?
        permitted
      end
    end

    class << self
      def check(grantee_identifier:, prc_referral:)
        at = Time.current
        return deny(:could_not_determine) unless readable?(grantee_identifier, prc_referral)

        decide(grantee_identifier, prc_referral, at)
      end

      private

      def decide(grantee_identifier, prc_referral, at)
        grants = matching_grants(grantee_identifier, prc_referral)
        return deny(:no_grant) unless grants.exists?
        return permit(prc_referral) if grants.open_at(at).exists?
        return deny(:revoked) if grants.revoked.exists?

        deny(:expired)
      end

      def readable?(grantee_identifier, prc_referral)
        grantee_string?(grantee_identifier) && referral_record?(prc_referral)
      end

      # Blank after strip is not an identifier. The stored value is matched
      # exactly: this strip is only the blank check, never a rewrite. Only
      # UTF-8 and US-ASCII are identifiers. A string that is not valid in
      # its encoding, or that contains a NUL byte, is not an identifier
      # either. Encoding is checked before any comparison or strip, so a
      # foreign encoding cannot raise.
      def grantee_string?(value)
        value.is_a?(String) &&
          [ Encoding::UTF_8, Encoding::US_ASCII ].include?(value.encoding) &&
          value.valid_encoding? &&
          !value.include?("\0") &&
          !value.strip.empty?
      end

      def referral_record?(value)
        value.is_a?(PrcReferral) && value.persisted?
      end

      def matching_grants(grantee_identifier, prc_referral)
        ReferralAccessGrant.for_grantee(grantee_identifier).where(prc_referral_id: prc_referral.id)
      end

      def permit(prc_referral)
        fresh = PrcReferral.find_by(id: prc_referral.id)
        return deny(:could_not_determine) if fresh.nil?

        Decision.new(permitted: true, reason: :granted, summary: status_summary(fresh))
      end

      def status_summary(referral)
        {
          referral_identifier: referral.referral_identifier,
          status: referral.status
        }.freeze
      end

      def deny(reason)
        Decision.new(permitted: false, reason: reason, summary: nil)
      end
    end
  end
end
