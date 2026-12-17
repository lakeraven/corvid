# frozen_string_literal: true

module Corvid
  # corvid#328: evaluates a PRC referral against its tenant's
  # alternate-resource policy and, through record!, writes the append-only
  # AlternateResourcePolicyApplication audit row.
  #
  # Absence never verifies (42 CFR 136.61). A missing check row, a row that
  # is not current for the date of service, no policy in force, or more than
  # one policy in force is could_not_determine with its reason, never
  # no_alternate_resource. So is an as_of at or after the database clock
  # (as_of_not_placeable): policies recorded at or before it could still
  # arrive, so no answer for it is final. Freshness is AlternateResourceCheck#current_for?
  # alone, so with a resolved policy no_alternate_resource agrees with
  # AlternateResourceCheck.all_exhausted?.
  #
  # Policy resolution uses the referral's tenant_identifier. Evaluating a
  # referral of a tenant other than the current TenantContext is refused
  # with CrossTenantAccessError rather than mixing tenants.
  class AlternateResourcePolicyEvaluator
    Result = Data.define(:outcome, :reason, :policy, :policy_key, :policy_version, :rule_type, :sources)

    def self.evaluate(prc_referral, date_of_service:, as_of: Time.current)
      new(prc_referral, date_of_service: date_of_service, as_of: as_of).evaluate
    end

    # Evaluates and stores one AlternateResourcePolicyApplication from the
    # result. Raises ActiveRecord::RecordInvalid when determination is not
    # a determination of this referral in this tenant.
    def self.record!(prc_referral, date_of_service:, as_of: Time.current, determination: nil)
      result = evaluate(prc_referral, date_of_service: date_of_service, as_of: as_of)
      AlternateResourcePolicyApplication.create!(
        tenant_identifier: prc_referral.tenant_identifier,
        facility_identifier: prc_referral.facility_identifier,
        prc_referral: prc_referral,
        determination: determination,
        alternate_resource_policy: result.policy,
        policy_key: result.policy_key,
        policy_version: result.policy_version,
        rule_type: result.rule_type,
        outcome: result.outcome,
        reason: result.reason,
        date_of_service: date_of_service,
        evaluated_at: as_of,
        sources: result.sources
      )
    end

    def initialize(prc_referral, date_of_service:, as_of:)
      raise ArgumentError, "date_of_service must be a Date" unless date_of_service.instance_of?(::Date)
      unless as_of.is_a?(::Time) || as_of.is_a?(ActiveSupport::TimeWithZone)
        raise ArgumentError, "as_of must be a Time"
      end

      @prc_referral = prc_referral
      @date_of_service = date_of_service
      @as_of = as_of
    end

    def evaluate
      tenant = referral_tenant!
      sources = evaluate_sources
      resolution = AlternateResourcePolicy.resolve(
        tenant_identifier: tenant, date_of_service: @date_of_service, as_of: @as_of
      )

      case resolution.status
      when :resolved then resolved_result(resolution.policy, sources)
      when :none_in_force then unresolved_result("no_policy_in_force", sources)
      when :ambiguous then unresolved_result("ambiguous_policy", sources)
      when :indeterminate then unresolved_result("as_of_not_placeable", sources)
      else raise ArgumentError, "unknown policy resolution status"
      end
    end

    private

    # The referral's tenant, which must be the current TenantContext.
    def referral_tenant!
      tenant = @prc_referral.tenant_identifier
      current = TenantContext.require_tenant!
      if tenant.blank? || tenant != current
        raise CrossTenantAccessError, "referral does not belong to the current tenant"
      end

      tenant
    end

    # One string-keyed Hash per RESOURCE_TYPES entry, in that order.
    def evaluate_sources
      by_type = @prc_referral.alternate_resource_checks.reload.index_by(&:resource_type)
      AlternateResourceCheck::RESOURCE_TYPES.map do |type|
        check = by_type[type]
        { "resource_type" => type, "status" => check&.status, "finding" => finding_for(check) }.freeze
      end.freeze
    end

    # Only a current answer is a finding. Anything else, including no row,
    # pending_enrollment, or a row outside its period, is unknown.
    def finding_for(check)
      return "unknown" if check.nil?
      return "unknown" unless check.current_for?(@date_of_service, as_of: @as_of)
      return "unavailable" if AlternateResourceCheck::UNAVAILABLE_STATUSES.include?(check.status)
      return "available" if check.enrolled?

      "unknown"
    end

    def resolved_result(policy, sources)
      outcome, reason = outcome_for(policy.rule_type, sources)
      Result.new(
        outcome: outcome, reason: reason, policy: policy, policy_key: policy.policy_key,
        policy_version: policy.version, rule_type: policy.rule_type, sources: sources
      )
    end

    def unresolved_result(reason, sources)
      Result.new(
        outcome: "could_not_determine", reason: reason, policy: nil, policy_key: nil,
        policy_version: nil, rule_type: nil, sources: sources
      )
    end

    # A rule type this code does not know is refused, never guessed.
    def outcome_for(rule_type, sources)
      case rule_type
      when "payer_of_last_resort" then payer_of_last_resort_outcome(sources)
      else raise ArgumentError, "unknown alternate resource rule type"
      end
    end

    # payer_of_last_resort: an available resource pays first; every
    # resource current and unavailable leaves none; anything else is
    # unverified.
    def payer_of_last_resort_outcome(sources)
      findings = sources.map { |source| source["finding"] }
      return [ "alternate_resource_available", nil ] if findings.include?("available")
      return [ "no_alternate_resource", nil ] if findings.all?("unavailable")

      [ "could_not_determine", "unverified_resources" ]
    end
  end
end
