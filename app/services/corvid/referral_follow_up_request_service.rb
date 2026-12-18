# frozen_string_literal: true

module Corvid
  # Staff enter a treating provider's follow-up request against an existing
  # PRC referral (corvid#960). `tenant:` is required and a blank value raises
  # MissingTenantContextError; TenantContext is never read to fill one in. A
  # conflicting ambient tenant raises CrossTenantAccessError.
  #
  # `#submit` fails closed and returns a Result whose outcome says whether
  # the request was :submitted, :determined_no (the data is present and
  # refused) or :could_not_determine (data is missing or unresolvable). The
  # checks run in this order, and the first refusal wins:
  #
  # 1. Inputs, before any lookup: provider and staff identifiers present;
  #    diagnosis and service codes Arrays of well-formed Strings, never
  #    coerced; urgency in the list; record tokens well-formed vault tokens
  #    that are not patient, practitioner or referral references; submitted_at
  #    a Time or TimeWithZone (a String, Integer, Date or DateTime is refused).
  # 2. The referral, looked up by this service's explicit tenant (and
  #    facility, when set). A referral in another tenant is answered exactly
  #    as a missing one.
  # 3. The provider: an active member (started, not ended) of the referral
  #    case's active care team in this tenant. A case with no care team, or
  #    one in another tenant, cannot be determined.
  # 4. Every record token resolves through the vault. A vault error cannot be
  #    determined; no exception escapes.
  #
  # Only then is the request written, inside this tenant, with the care team
  # row locked and the membership checked again. No row is written for any
  # other outcome, and the referral itself is never changed.
  class ReferralFollowUpRequestService
    include ExplicitTenantScope

    Result = Data.define(:outcome, :reason, :request)

    SUBMITTED_AT_TYPES = [ ::Time, ::ActiveSupport::TimeWithZone ].freeze

    attr_reader :tenant, :facility

    def initialize(tenant:, facility: nil)
      assign_explicit_scope!(tenant: tenant, facility: facility)
    end

    def submit(referral_identifier:, provider_identifier:, entered_by_identifier:, service_codes:,
               diagnosis_codes:, urgency:, record_tokens: [], submitted_at: Time.current)
      guard_ambient_tenant!

      input_refusal = refuse_input(provider_identifier: provider_identifier,
                                   entered_by_identifier: entered_by_identifier,
                                   service_codes: service_codes, diagnosis_codes: diagnosis_codes,
                                   urgency: urgency, record_tokens: record_tokens, submitted_at: submitted_at)
      return determined_no(input_refusal) if input_refusal

      referral, lookup_refusal = find_referral(referral_identifier)
      return could_not_determine(lookup_refusal) if lookup_refusal

      guard_referral!(referral)

      team_id, team_refusal = care_team_for(referral)
      return could_not_determine(team_refusal) if team_refusal
      return determined_no(:provider_not_on_referral) unless provider_on_team?(team_id, provider_identifier)

      vault_refusal = unresolved_token_reason(record_tokens)
      return could_not_determine(vault_refusal) if vault_refusal

      create_request(referral, team_id,
                     requesting_provider_identifier: provider_identifier,
                     entered_by_identifier: entered_by_identifier, urgency: urgency,
                     service_codes: service_codes, diagnosis_codes: diagnosis_codes,
                     record_tokens: record_tokens, submitted_at: submitted_at)
    end

    private

    def submitted(request) = Result.new(outcome: :submitted, reason: nil, request: request)
    def determined_no(reason) = Result.new(outcome: :determined_no, reason: reason, request: nil)
    def could_not_determine(reason) = Result.new(outcome: :could_not_determine, reason: reason, request: nil)

    def present_string?(value)
      value.is_a?(::String) && value.strip.present?
    end

    # nil or [] is a missing list; anything else that is not a valid list
    # (a String, a non-String entry, too many entries) is invalid.
    def list_refusal(value, range, missing:, invalid:, &predicate)
      return missing if value.nil? || value == []
      return invalid unless ReferralFollowUpRequest.valid_list?(value, range, &predicate)

      nil
    end

    def refuse_input(provider_identifier:, entered_by_identifier:, service_codes:, diagnosis_codes:, urgency:,
                     record_tokens:, submitted_at:)
      model = ReferralFollowUpRequest
      return :missing_provider unless present_string?(provider_identifier)
      return :missing_entered_by unless present_string?(entered_by_identifier)

      list_refusal(diagnosis_codes, model::DIAGNOSIS_CODES_RANGE,
                   missing: :missing_diagnosis_codes, invalid: :invalid_diagnosis_code) { |c| model.diagnosis_code?(c) } ||
        list_refusal(service_codes, model::SERVICE_CODES_RANGE,
                     missing: :missing_service_codes, invalid: :invalid_service_code) { |c| model.service_code?(c) } ||
        (:invalid_urgency unless urgency.is_a?(::String) && model::URGENCIES.include?(urgency)) ||
        (:invalid_record_token unless model.valid_list?(record_tokens, model::RECORD_TOKENS_RANGE) { |t| model.record_token?(t) }) ||
        (:invalid_submitted_at unless submitted_time?(submitted_at))
    end

    # Only a value that is already an instant. A String, Integer, Date or
    # DateTime would be cast by guessing a zone or a time of day.
    def submitted_time?(value)
      SUBMITTED_AT_TYPES.any? { |type| value.is_a?(type) }
    end

    # Explicit tenant (and facility) filter on an unscoped query: the ambient
    # TenantContext is never what selects the referral.
    def find_referral(referral_identifier)
      return [ nil, :referral_not_found ] unless present_string?(referral_identifier)

      scope = PrcReferral.unscoped.where(tenant_identifier: tenant, referral_identifier: referral_identifier)
      scope = scope.where(facility_identifier: facility) if facility
      matches = scope.limit(2).to_a
      return [ nil, :referral_not_found ] if matches.empty?
      return [ nil, :referral_ambiguous ] if matches.size > 1

      [ matches.first, nil ]
    end

    # The care team id for the referral's case, read with an explicit tenant
    # filter. No team, or one outside this tenant, cannot be determined.
    def care_team_for(referral)
      team_id = Case.unscoped.where(id: referral.case_id, tenant_identifier: tenant).pick(:care_team_id)
      return [ nil, :care_team_unknown ] if team_id.nil?
      return [ nil, :care_team_unknown ] unless care_teams.exists?(id: team_id)

      [ team_id, nil ]
    end

    def care_teams
      CareTeam.unscoped.where(tenant_identifier: tenant)
    end

    # An active team, and a member who has started (start_date nil or not
    # after today) and has not ended.
    def provider_on_team?(team_id, provider_identifier)
      return false unless care_teams.active_teams.exists?(id: team_id)

      CareTeamMember.active
        .where(care_team_id: team_id, practitioner_identifier: provider_identifier)
        .where("start_date IS NULL OR start_date <= ?", Date.current)
        .exists?
    end

    # Every token must resolve. A configured gateway or adapter may raise
    # anything, so any StandardError from the vault call is an outage that
    # cannot be determined, never an exception out of submit.
    def unresolved_token_reason(record_tokens)
      gateway = Corvid.vault_text_gateway
      record_tokens.each do |token|
        resolved =
          begin
            gateway.dereference(token)
          rescue StandardError
            return :vault_unavailable
          end
        return :record_token_unresolved if resolved.nil?
      end
      nil
    end

    # The team row lock serialises this insert against other writers that
    # lock the team, and the membership is checked again under it.
    def create_request(referral, team_id, **attrs)
      with_service_tenant do
        ReferralFollowUpRequest.transaction do
          care_teams.lock.find_by(id: team_id)
          next determined_no(:provider_not_on_referral) unless provider_on_team?(team_id,
                                                                                  attrs[:requesting_provider_identifier])

          submitted(ReferralFollowUpRequest.create!(
            prc_referral: referral, tenant_identifier: tenant, facility_identifier: referral.facility_identifier,
            source: "staff_entry", **attrs
          ))
        end
      end
    end
  end
end
