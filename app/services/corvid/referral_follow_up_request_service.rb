# frozen_string_literal: true

module Corvid
  # Staff enter a treating provider's follow-up request against an existing
  # PRC referral (corvid#960). `tenant:` is required and a blank value raises
  # MissingTenantContextError; TenantContext is never read to fill one in. A
  # conflicting ambient tenant raises CrossTenantAccessError.
  #
  # `#submit` fails closed and returns a Result whose outcome is :submitted,
  # :determined_no (the request as given is refused) or :could_not_determine
  # (something the service must look up is missing, unavailable or changed).
  # The checks run in this order, and the first refusal wins:
  #
  # 1. Inputs, before any lookup: provider and staff identifiers present and
  #    bounded identifiers (never free text); diagnosis and service codes
  #    Arrays of well-formed Strings, never coerced; urgency in the list;
  #    submitted_at a Time or TimeWithZone from 2000-01-01 UTC to five
  #    minutes from now.
  # 2. The referral, looked up by this service's explicit tenant (and
  #    facility, when set). A referral in another tenant is answered exactly
  #    as a missing one. A blank or malformed referral identifier is
  #    :could_not_determine :referral_not_found, because the lookup cannot
  #    be made with it.
  # 3. The care team: the referral case's team in this tenant (none, or one
  #    in another tenant, cannot be determined), active, with the provider an
  #    active member (started, not ended).
  # 4. Each code list is stored in the vault under the referral's case; only
  #    the tokens are kept (ADR 0003 §1). No exception escapes.
  # 5. Inside this tenant, in a transaction, the referral, the case's care
  #    team and the membership are read again before the insert, bypassing
  #    the query cache, so a change made while the codes were being stored,
  #    including one committed by another connection, is refused rather
  #    than recorded. That re-read narrows the window; it does not lock out
  #    a concurrent change.
  #
  # Reasons, by outcome:
  #
  # - :determined_no: :missing_provider, :invalid_provider,
  #   :missing_entered_by, :invalid_entered_by, :missing_diagnosis_codes,
  #   :invalid_diagnosis_code, :missing_service_codes, :invalid_service_code,
  #   :invalid_urgency, :invalid_submitted_at, :care_team_inactive,
  #   :provider_not_on_referral.
  # - :could_not_determine: :referral_not_found (no such referral in this
  #   tenant, a blank or malformed identifier, the referral gone at the
  #   re-read, or a foreign key failure at insert), :referral_ambiguous,
  #   :care_team_unknown, :vault_unavailable (the store raised),
  #   :vault_token_unusable (the store returned something that is not a vault
  #   token), :referral_changed (the referral moved to another case after the
  #   codes were stored under its case).
  #
  # No row is written for any outcome but :submitted, and the referral itself
  # is never changed. Vault blobs are not rolled back, though: codes stored
  # before a later refusal (the second store fails, the re-read refuses, the
  # insert fails, or a caller's enclosing transaction rolls back) stay in the
  # vault, unreferenced by any row, because the vault port has no delete
  # operation. Other store-then-write paths behave the same way
  # (PrcReferral#deny_exception_review!).
  class ReferralFollowUpRequestService
    include ExplicitTenantScope

    Result = Data.define(:outcome, :reason, :request)

    SUBMITTED_AT_TYPES = [ ::Time, ::ActiveSupport::TimeWithZone ].freeze
    EARLIEST_SUBMITTED_AT = ::Time.utc(2000, 1, 1).freeze
    SUBMITTED_AT_CLOCK_SKEW = 5.minutes

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil)
      assign_explicit_scope!(tenant: tenant, facility: facility)
    end

    def submit(referral_identifier:, provider_identifier:, entered_by_identifier:, service_codes:,
               diagnosis_codes:, urgency:, submitted_at: Time.current)
      guard_ambient_tenant!

      input_refusal = refuse_input(provider_identifier: provider_identifier,
                                   entered_by_identifier: entered_by_identifier,
                                   service_codes: service_codes, diagnosis_codes: diagnosis_codes,
                                   urgency: urgency, submitted_at: submitted_at)
      return determined_no(input_refusal) if input_refusal

      referral, lookup_refusal = find_referral(referral_identifier)
      return could_not_determine(lookup_refusal) if lookup_refusal

      guard_referral!(referral)

      team_refusal = care_team_refusal(referral.case_id, provider_identifier)
      return team_refusal if team_refusal

      tokens, vault_refusal = store_codes(referral, diagnosis_codes: diagnosis_codes, service_codes: service_codes)
      return could_not_determine(vault_refusal) if vault_refusal

      create_request(referral, requesting_provider_identifier: provider_identifier,
                               entered_by_identifier: entered_by_identifier, urgency: urgency,
                               submitted_at: submitted_at, **tokens)
    end

    private

    def submitted(request) = Result.new(outcome: :submitted, reason: nil, request: request)
    def determined_no(reason) = Result.new(outcome: :determined_no, reason: reason, request: nil)
    def could_not_determine(reason) = Result.new(outcome: :could_not_determine, reason: reason, request: nil)

    def model = ReferralFollowUpRequest

    # nil, or a String of whitespace only, is missing. Anything else that is
    # not a bounded identifier (free text, too long, a NUL, invalid UTF-8, a
    # non-String) is invalid.
    def identifier_refusal(value, missing:, invalid:)
      return missing if value.nil?
      return missing if value.is_a?(::String) && value.valid_encoding? && value.strip.empty?
      return invalid unless model.identifier?(value)

      nil
    end

    # nil or [] is a missing list; anything else that is not a valid list
    # (a String, a non-String entry, too many entries) is invalid.
    def list_refusal(value, range, missing:, invalid:, &predicate)
      return missing if value.nil? || value == []
      return invalid unless model.valid_list?(value, range, &predicate)

      nil
    end

    def refuse_input(provider_identifier:, entered_by_identifier:, service_codes:, diagnosis_codes:, urgency:,
                     submitted_at:)
      identifier_refusal(provider_identifier, missing: :missing_provider, invalid: :invalid_provider) ||
        identifier_refusal(entered_by_identifier, missing: :missing_entered_by, invalid: :invalid_entered_by) ||
        list_refusal(diagnosis_codes, model::DIAGNOSIS_CODES_RANGE,
                     missing: :missing_diagnosis_codes, invalid: :invalid_diagnosis_code) { |c| model.diagnosis_code?(c) } ||
        list_refusal(service_codes, model::SERVICE_CODES_RANGE,
                     missing: :missing_service_codes, invalid: :invalid_service_code) { |c| model.service_code?(c) } ||
        (:invalid_urgency unless urgency.is_a?(::String) && model::URGENCIES.include?(urgency)) ||
        (:invalid_submitted_at unless submitted_time?(submitted_at))
    end

    # Only a value that is already an instant (a String, Integer, Date or
    # DateTime would be cast by guessing a zone or a time of day), and only
    # one from 2000 up to a few minutes of clock skew ahead of now.
    def submitted_time?(value)
      return false unless SUBMITTED_AT_TYPES.any? { |type| value.is_a?(type) }

      value >= EARLIEST_SUBMITTED_AT && value <= Time.current + SUBMITTED_AT_CLOCK_SKEW
    end

    # Explicit tenant (and facility) filter on an unscoped query: the ambient
    # TenantContext is never what selects the referral.
    def find_referral(referral_identifier)
      return [ nil, :referral_not_found ] unless model.identifier?(referral_identifier)

      scope = PrcReferral.unscoped.where(tenant_identifier: tenant, referral_identifier: referral_identifier)
      scope = scope.where(facility_identifier: facility) if facility
      matches = scope.limit(2).to_a
      return [ nil, :referral_not_found ] if matches.empty?
      return [ nil, :referral_ambiguous ] if matches.size > 1

      [ matches.first, nil ]
    end

    # Reads the case's care team with an explicit tenant filter. No team, or
    # one outside this tenant, cannot be determined; an inactive team, or a
    # provider who is not an active member, is determined no. nil when the
    # provider is on the referral.
    def care_team_refusal(case_id, provider_identifier)
      team_id = Case.unscoped.where(id: case_id, tenant_identifier: tenant).pick(:care_team_id)
      return could_not_determine(:care_team_unknown) if team_id.nil?

      status = CareTeam.unscoped.where(id: team_id, tenant_identifier: tenant).pick(:status)
      return could_not_determine(:care_team_unknown) if status.nil?
      return determined_no(:care_team_inactive) unless status == "active"
      return determined_no(:provider_not_on_referral) unless active_member?(team_id, provider_identifier)

      nil
    end

    # A member who has started (start_date nil or not after today) and has
    # not ended.
    def active_member?(team_id, provider_identifier)
      CareTeamMember.active
        .where(care_team_id: team_id, practitioner_identifier: provider_identifier)
        .where("start_date IS NULL OR start_date <= ?", Date.current)
        .exists?
    end

    # Stores each code list under the referral's case, diagnoses first. A
    # configured gateway or adapter may raise anything: a StandardError or a
    # NotImplementedError (an unimplemented port) is an outage, and a
    # returned value that is not a vault token is unusable. Both cannot be
    # determined; neither is an exception out of submit.
    def store_codes(referral, diagnosis_codes:, service_codes:)
      gateway = Corvid.vault_text_gateway
      case_token = referral.case_id.to_s
      tokens = {}
      { diagnosis_codes: diagnosis_codes, service_codes: service_codes }.each do |kind, codes|
        token =
          begin
            gateway.store(case_token: case_token, kind: kind, text: codes.join(","))
          rescue StandardError, NotImplementedError
            return [ nil, :vault_unavailable ]
          end
        return [ nil, :vault_token_unusable ] unless model.vault_token?(token)

        tokens[:"#{kind}_token"] = token
      end
      [ tokens, nil ]
    end

    # Re-reads the referral, the case's care team and the membership inside
    # the insert transaction, bypassing the query cache: the first check ran
    # the same SQL with the same binds, so a cached answer would hide a
    # change committed by another connection while the codes were stored.
    # The re-read narrows the window; it does not lock out a concurrent
    # change. A referral now under a different case than the one the codes
    # were stored under cannot be determined. A referral deleted before the
    # insert commits fails the foreign key, which cannot be determined
    # either.
    def create_request(referral, **attrs)
      with_service_tenant do
        ReferralFollowUpRequest.transaction(requires_new: true) do
          refusal = ActiveRecord::Base.uncached { recheck_refusal(referral, attrs[:requesting_provider_identifier]) }
          next refusal if refusal

          submitted(ReferralFollowUpRequest.create!(
            prc_referral: referral, tenant_identifier: tenant, facility_identifier: referral.facility_identifier,
            source: "staff_entry", **attrs
          ))
        end
      end
    rescue ActiveRecord::InvalidForeignKey
      could_not_determine(:referral_not_found)
    end

    # The final re-check, run uncached by create_request: the referral's
    # case, then the case's care team and membership. nil when the request
    # may be inserted.
    def recheck_refusal(referral, provider_identifier)
      case_id = PrcReferral.unscoped.where(id: referral.id, tenant_identifier: tenant).pick(:case_id)
      return could_not_determine(:referral_not_found) if case_id.nil?
      return could_not_determine(:referral_changed) unless case_id == referral.case_id

      care_team_refusal(case_id, provider_identifier)
    end
  end
end
