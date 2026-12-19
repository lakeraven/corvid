# frozen_string_literal: true

module Corvid
  # corvid#328: one append-only audit row per evaluation of a PRC referral
  # against its tenant's alternate-resource policy. It records which policy
  # version was applied (or that none resolved), which sources were checked,
  # what was found for each, and the outcome. Written only by
  # AlternateResourcePolicyEvaluator.record!.
  #
  # could_not_determine always carries a reason; the two determined
  # outcomes never do and always name the policy that produced them.
  #
  # sources= stores what the jsonb column would store (keys and symbol
  # values become strings), so the value assigned, validated, written and
  # read back are the same.
  #
  # Every source must be consistent (its finding agrees with its status;
  # see AlternateResourcePolicyEvaluator), on every row. A recorded
  # unresolved row (could_not_determine, a reason in
  # UNRESOLVED_POLICY_REASONS, and no policy fields at all) needs no
  # policy. Every other row must load its policy from the database in
  # this tenant and record the outcome and reason that rule type gives
  # for its sources, as
  # AlternateResourcePolicyEvaluator.recorded_outcome_for answers it, the
  # same answer replay gives: sources that are not well formed or not
  # consistent give could_not_determine unverified_resources. A policy
  # that cannot be loaded, or an unknown rule type, is refused, never
  # guessed. A row naming no policy need not record every resource type;
  # an empty sources array stays valid. These checks
  # (sources_contradictions) run as validation and again in a before_save
  # guard, so save(validate: false) refuses a contradictory row before any
  # INSERT: save returns false, save! raises
  # ActiveRecord::RecordNotSaved, and nothing is written. Codes only: no
  # patient data (ADR 0003).
  class AlternateResourcePolicyApplication < ::ActiveRecord::Base
    self.table_name = "corvid_alternate_resource_policy_applications"

    include TenantScoped

    # Same sets as the corvid_ar_policy_apps_* CHECK constraints.
    OUTCOMES = %w[no_alternate_resource alternate_resource_available could_not_determine].freeze
    REASONS = %w[no_policy_in_force ambiguous_policy unverified_resources as_of_not_placeable].freeze
    # Reasons that mean no policy resolved, so no policy is recorded.
    # as_of_not_placeable: as_of was at or after the database clock, so
    # policies recorded at or before it could still arrive.
    UNRESOLVED_POLICY_REASONS = %w[no_policy_in_force ambiguous_policy as_of_not_placeable].freeze

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral"
    belongs_to :alternate_resource_policy, class_name: "Corvid::AlternateResourcePolicy", optional: true
    belongs_to :determination, class_name: "Corvid::Determination", optional: true

    validates :outcome, inclusion: { in: OUTCOMES }
    validates :reason, inclusion: { in: REASONS }, if: :could_not_determine?
    validates :reason, absence: true, unless: :could_not_determine?
    validates :date_of_service, presence: true
    validates :evaluated_at, presence: true
    validate :prc_referral_in_same_tenant
    validate :determination_on_same_tenant_and_referral
    validate :policy_fields_match_policy
    validate :policy_matches_outcome
    validate :sources_agree

    # Runs whether or not validation did; see sources_contradictions.
    before_save :refuse_contradictory_sources

    scope :for_referral, ->(prc_referral) {
      where(tenant_identifier: prc_referral.tenant_identifier, prc_referral_id: prc_referral.id)
    }

    # Append-only: a persisted row is read-only, so update, save and
    # destroy raise ActiveRecord::ReadOnlyRecord. save and save! refuse
    # before validation runs, so the refusal never reads as invalid data.
    def readonly?
      persisted? || super
    end

    def save(...)
      refuse_if_readonly!
      super
    end

    def save!(...)
      refuse_if_readonly!
      super
    end

    # Assigns sources as the jsonb column stores them: the type's own cast,
    # a JSON serialize and deserialize round trip.
    def sources=(value)
      super(self.class.type_for_attribute("sources").cast(value))
    end

    def could_not_determine?
      outcome == "could_not_determine"
    end

    private

    def refuse_if_readonly!
      raise ActiveRecord::ReadOnlyRecord, "#{self.class.name} is append-only" if readonly?
    end

    def sources_agree
      sources_contradictions.each { |message| errors.add(:sources, message) }
    end

    def refuse_contradictory_sources
      contradictions = sources_contradictions
      return if contradictions.empty?

      contradictions.each { |message| errors.add(:sources, message) }
      throw :abort
    end

    # Shared by validation and the before_save guard. An inconsistent
    # source contradicts any row. A recorded unresolved row needs no
    # policy. Every other row is contradicted when its policy cannot be
    # loaded in this tenant, when that rule type is unknown, or when the
    # outcome and reason are not what the rule type gives for these
    # sources. The load is a database read with an explicit tenant filter,
    # never the in-memory association, so a policy that cannot be checked
    # refuses the write before any INSERT.
    def sources_contradictions
      contradictions = source_shape_contradictions
      return contradictions if recorded_unresolved_without_policy?

      loaded = policy_for_outcome_check
      if loaded.nil?
        contradictions << "cannot be checked: the recorded policy could not be loaded in this tenant"
        return contradictions
      end

      contradictions + outcome_contradictions(loaded)
    end

    def source_shape_contradictions
      if !sources.is_a?(::Array)
        [ "must be an Array" ]
      elsif !sources.all? { |source| AlternateResourcePolicyEvaluator.consistent_source?(source) }
        [ "must each have a finding that agrees with a known status" ]
      else
        []
      end
    end

    # could_not_determine for an unresolved-policy reason, with no policy
    # fields recorded. That row does not name a policy to load.
    def recorded_unresolved_without_policy?
      could_not_determine? &&
        UNRESOLVED_POLICY_REASONS.include?(reason) &&
        alternate_resource_policy_id.nil? &&
        policy_key.nil? && policy_version.nil? && rule_type.nil?
    end

    # The policy this row names, loaded in this tenant, or nil when the
    # tenant or any identity field is missing or no such row exists.
    # Never the in-memory association.
    def policy_for_outcome_check
      return nil if tenant_identifier.blank? || policy_identity_incomplete?

      AlternateResourcePolicy.unscoped.where(
        tenant_identifier: tenant_identifier,
        id: alternate_resource_policy_id,
        policy_key: policy_key,
        version: policy_version,
        rule_type: rule_type
      ).first
    end

    def policy_identity_incomplete?
      alternate_resource_policy_id.nil? || policy_key.nil? || policy_version.nil? || rule_type.nil?
    end

    def outcome_contradictions(policy)
      expected = AlternateResourcePolicyEvaluator.recorded_outcome_for(policy.rule_type, self)
      return [] if [ outcome, reason ] == expected

      [ "must give the recorded outcome and reason under the policy's rule type" ]
    rescue ArgumentError
      [ "cannot be checked against an unknown rule type" ]
    end

    def prc_referral_in_same_tenant
      return if prc_referral.nil?
      return if tenant_identifier.present? && prc_referral.tenant_identifier == tenant_identifier

      errors.add(:prc_referral, "must belong to the same tenant")
    end

    def determination_on_same_tenant_and_referral
      return if determination.nil?

      unless tenant_identifier.present? && determination.tenant_identifier == tenant_identifier
        errors.add(:determination, "must belong to the same tenant")
      end
      return if determination_for_this_referral?

      errors.add(:determination, "must be a determination on this referral")
    end

    def determination_for_this_referral?
      !prc_referral_id.nil? &&
        determination.determinable_type == Corvid::PrcReferral.polymorphic_name &&
        determination.determinable_id == prc_referral_id
    end

    # The id, key, version and rule type are stored together or not at
    # all, and name the referenced policy of the same tenant.
    def policy_fields_match_policy
      policy = alternate_resource_policy
      if policy.nil?
        if alternate_resource_policy_id || policy_key || policy_version || rule_type
          errors.add(:alternate_resource_policy, "must be set with policy_key, policy_version and rule_type")
        end
        return
      end

      errors.add(:alternate_resource_policy, "must belong to the same tenant") unless policy.tenant_identifier == tenant_identifier
      return if policy.policy_key == policy_key && policy.version == policy_version && policy.rule_type == rule_type

      errors.add(:alternate_resource_policy, "key, version and rule_type must match the policy")
    end

    # A determined outcome or unverified_resources comes from a resolved
    # policy; no_policy_in_force, ambiguous_policy and as_of_not_placeable
    # never name one.
    def policy_matches_outcome
      unresolved = could_not_determine? && UNRESOLVED_POLICY_REASONS.include?(reason)
      if unresolved && !alternate_resource_policy.nil?
        errors.add(:alternate_resource_policy, "must be empty when no policy resolved")
      elsif !unresolved && alternate_resource_policy.nil?
        errors.add(:alternate_resource_policy, "must be present for this outcome")
      end
    end
  end
end
