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
  #
  # replay(application) answers a recorded decision again from the row
  # stored for this tenant. It reloads that row first and then reads only
  # what was stored: outcome, reason, policy identity and sources. An
  # in-memory edit of the given instance, including one already marked
  # applied, is ignored. An unsaved instance, a deleted row, a reload that
  # fails, or an id that is not a row of this tenant is could_not_determine
  # (recorded_application_not_found), with no policy fields and no sources.
  # Replay never runs a fresh as_of query (AlternateResourcePolicy.resolve)
  # and writes nothing. A named version that cannot be found, in that
  # tenant with those stored fields, is could_not_determine
  # (recorded_policy_not_found), never another version or another tenant's
  # policy. Otherwise replay re-derives the outcome from the stored sources
  # and answers could_not_determine (unverified_resources), keeping the
  # recorded policy, key, version and rule type, whenever the sources do
  # not name every resource type exactly once with a known finding, include
  # an inconsistent source, cannot be read, or give an outcome and reason
  # other than those recorded. Replay never returns a determined outcome
  # its own stored sources do not give.
  #
  # A source is consistent when its status is nil or an
  # AlternateResourceCheck status and its finding agrees with it:
  # "unavailable" needs a status in UNAVAILABLE_STATUSES, "available" needs
  # "enrolled", and "unknown" takes any known status or nil. When a recorded
  # finding and status disagree, neither is trusted. The sources evaluate
  # builds from check rows are consistent by construction (finding_for).
  # recorded_outcome_for is the one answer replay and
  # AlternateResourcePolicyApplication's validation both use, so the two
  # can never disagree. Validation passes the instance it is checking,
  # including one not yet saved, and does not reload. Replay passes only
  # the row it just loaded.
  #
  # Accepted limit: evaluate and record! are a new decision, not a replay.
  # Their as_of query may see a policy row that committed after as_of with
  # an earlier created_at; the decision then recorded names the version it
  # used, and replay keeps to that version.
  class AlternateResourcePolicyEvaluator
    Result = Data.define(:outcome, :reason, :policy, :policy_key, :policy_version, :rule_type, :sources)

    # A replayed decision whose recorded policy version cannot be found.
    RECORDED_POLICY_NOT_FOUND = "recorded_policy_not_found"
    # A replay whose stored application row cannot be loaded in this tenant.
    RECORDED_APPLICATION_NOT_FOUND = "recorded_application_not_found"

    FINDINGS = %w[unavailable available unknown].freeze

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

    # Answers a recorded AlternateResourcePolicyApplication again from the
    # row stored for this tenant. Writes nothing. Raises
    # CrossTenantAccessError when the instance belongs to a tenant other
    # than the current TenantContext, before the reload. An unsaved
    # instance, or a stored row that cannot be reloaded in this tenant, is
    # could_not_determine (recorded_application_not_found).
    def self.replay(application)
      Replay.new(application).call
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

    def outcome_for(rule_type, sources)
      self.class.outcome_for(rule_type, sources)
    end

    # A rule type this code does not know is refused, never guessed.
    def self.outcome_for(rule_type, sources)
      case rule_type
      when "payer_of_last_resort" then payer_of_last_resort_outcome(sources)
      else raise ArgumentError, "unknown alternate resource rule type"
      end
    end

    # payer_of_last_resort: an available resource pays first; every
    # resource current and unavailable leaves none; anything else is
    # unverified.
    def self.payer_of_last_resort_outcome(sources)
      findings = sources.map { |source| source["finding"] }
      return [ "alternate_resource_available", nil ] if findings.include?("available")
      return [ "no_alternate_resource", nil ] if findings.all?("unavailable")

      [ "could_not_determine", "unverified_resources" ]
    end
    private_class_method :payer_of_last_resort_outcome

    # The outcome and reason rule_type gives for an application's recorded
    # sources (recorded_sources): outcome_for when they are well formed and
    # consistent, and could_not_determine unverified_resources otherwise.
    # Raises ArgumentError for a rule type outcome_for does not know.
    def self.recorded_outcome_for(rule_type, application)
      unless AlternateResourcePolicy::RULE_TYPES.include?(rule_type)
        raise ArgumentError, "unknown alternate resource rule type"
      end

      sources = trusted_recorded_sources(application)
      return [ "could_not_determine", "unverified_resources" ] if sources.nil?

      outcome_for(rule_type, sources)
    end

    # Sources to judge. A persisted row contributes attribute_in_database
    # ("sources"); any other row contributes the value assigned through
    # sources=. Validation passes the instance under check, saved or not,
    # and does not reload. Replay passes a row just loaded in this tenant,
    # so the persisted branch is what the database stored.
    def self.recorded_sources(application)
      return application.attribute_in_database("sources") if application.persisted?

      application.sources
    end

    # recorded_sources when they are trusted, nil otherwise. An unsaved row
    # must also be trusted as assigned (read_attribute_before_type_cast),
    # for a value written past sources=, unless that is JSON text read back
    # from the database.
    def self.trusted_recorded_sources(application)
      sources = recorded_sources(application)
      return nil unless trusted_sources?(sources)
      return sources if application.persisted?

      assigned = application.read_attribute_before_type_cast("sources")
      assigned.is_a?(::String) || trusted_sources?(assigned) ? sources : nil
    end
    private_class_method :trusted_recorded_sources

    # Well formed and every source consistent.
    def self.trusted_sources?(sources)
      well_formed_sources?(sources) && sources.all? { |source| consistent_source?(source) }
    end

    # A string-keyed Hash whose status is nil or an AlternateResourceCheck
    # status and whose finding agrees with it (see the class comment).
    # Anything else, including a finding outside FINDINGS, is inconsistent.
    def self.consistent_source?(source)
      return false unless source.is_a?(::Hash)

      status = source["status"]
      return false unless status.nil? || AlternateResourceCheck.statuses.value?(status)

      case source["finding"]
      when "unavailable" then AlternateResourceCheck::UNAVAILABLE_STATUSES.include?(status)
      when "available" then status == "enrolled"
      when "unknown" then true
      else false
      end
    end

    # Recorded sources are well formed when they are an Array of
    # string-keyed Hashes naming each RESOURCE_TYPES entry exactly once,
    # each with a finding in FINDINGS.
    def self.well_formed_sources?(sources)
      return false unless sources.is_a?(::Array)
      return false unless sources.all? { |source| source.is_a?(::Hash) && source.keys.all?(::String) }

      types = sources.map { |source| source["resource_type"] }
      return false unless types.tally == AlternateResourceCheck::RESOURCE_TYPES.index_with(1)

      sources.all? { |source| FINDINGS.include?(source["finding"]) }
    end

    # One replay of a recorded application. Reloads the stored row for this
    # tenant and answers only from that row. When the row cannot be
    # reloaded, the answer is could_not_determine
    # (recorded_application_not_found). See the class comment.
    class Replay
      def initialize(application)
        @application = application
      end

      def call
        tenant = application_tenant!
        stored = stored_application(tenant)
        return application_not_found if stored.nil?
        return unresolved_replay(stored) if recorded_unresolved?(stored)

        policy = recorded_policy(tenant, stored)
        return not_found(stored) if policy.nil?

        outcome, reason = replay_outcome(policy, stored)
        Result.new(
          outcome: outcome, reason: reason, policy: policy, policy_key: policy.policy_key,
          policy_version: policy.version, rule_type: policy.rule_type, sources: recorded_sources(stored)
        )
      end

      private

      def application_tenant!
        tenant = @application.tenant_identifier
        current = TenantContext.require_tenant!
        if tenant.blank? || tenant != current
          raise CrossTenantAccessError, "application does not belong to the current tenant"
        end

        tenant
      end

      # The row stored for this tenant, or nil when there is nothing to
      # replay: the instance was never saved, the row is gone, or the read
      # failed. Later reads use this row, never @application.
      def stored_application(tenant)
        return nil unless @application.persisted?

        AlternateResourcePolicyApplication.unscoped.where(
          tenant_identifier: tenant, id: @application.id
        ).first
      rescue ActiveRecord::ActiveRecordError
        nil
      end

      def application_not_found
        Result.new(
          outcome: "could_not_determine", reason: RECORDED_APPLICATION_NOT_FOUND, policy: nil,
          policy_key: nil, policy_version: nil, rule_type: nil, sources: [].freeze
        )
      end

      # A recorded decision in which no policy resolved: no policy fields
      # and an unresolved-policy reason.
      def recorded_unresolved?(stored)
        stored.outcome == "could_not_determine" &&
          AlternateResourcePolicyApplication::UNRESOLVED_POLICY_REASONS.include?(stored.reason) &&
          stored.alternate_resource_policy_id.nil? &&
          stored.policy_key.nil? && stored.policy_version.nil? && stored.rule_type.nil?
      end

      def unresolved_replay(stored)
        could_not_determine(stored.reason, stored)
      end

      def not_found(stored)
        could_not_determine(RECORDED_POLICY_NOT_FOUND, stored)
      end

      def could_not_determine(reason, stored)
        Result.new(
          outcome: "could_not_determine", reason: reason, policy: nil, policy_key: nil,
          policy_version: nil, rule_type: nil, sources: recorded_sources(stored)
        )
      end

      # The one policy of this tenant with the recorded key, version and
      # rule type, and the recorded id when there is one; nil otherwise.
      def recorded_policy(tenant, stored)
        key = stored.policy_key
        version = stored.policy_version
        rule_type = stored.rule_type
        return nil if key.blank? || version.nil? || rule_type.blank?

        candidates = AlternateResourcePolicy
          .where(tenant_identifier: tenant, policy_key: key, version: version, rule_type: rule_type)
          .order(:id).limit(2).to_a
        return nil unless candidates.size == 1

        policy = candidates.first
        recorded_id = stored.alternate_resource_policy_id
        return nil unless recorded_id.nil? || policy.id == recorded_id
        return nil unless policy.tenant_identifier == tenant && policy.policy_key == key &&
          policy.version == version && policy.rule_type == rule_type

        policy
      end

      def recorded_sources(stored)
        AlternateResourcePolicyEvaluator.recorded_sources(stored)
      end

      # What the recorded sources give, when it is exactly the recorded
      # outcome and reason; could_not_determine unverified_resources on any
      # disagreement.
      def replay_outcome(policy, stored)
        derived = AlternateResourcePolicyEvaluator.recorded_outcome_for(policy.rule_type, stored)
        return derived if derived == [ stored.outcome, stored.reason ]

        [ "could_not_determine", "unverified_resources" ]
      end
    end
  end
end
