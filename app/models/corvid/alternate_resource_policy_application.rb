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
  # see AlternateResourcePolicyEvaluator), on every row. A row naming a
  # policy must record the outcome and reason its rule type gives for its
  # sources, as AlternateResourcePolicyEvaluator.recorded_outcome_for
  # answers it, the same answer replay gives: sources that are not well
  # formed or not consistent give could_not_determine unverified_resources.
  # An unknown rule type is refused. A row naming no policy need not record
  # every resource type; an empty sources array stays valid. These checks
  # (sources_contradictions) run as validation and again in a before_save
  # guard, so save(validate: false) refuses a contradictory row too: save
  # returns false, save! raises ActiveRecord::RecordNotSaved, and nothing
  # is written. Codes only: no patient data (ADR 0003).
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

    # The ways the sources contradict the row, shared by validation and the
    # before_save guard: sources that are not an Array or include an
    # inconsistent source, on any row; on a row naming a policy, an outcome
    # and reason other than what its rule type gives for its sources, or an
    # unknown rule type (refused, never guessed).
    def sources_contradictions
      contradictions = []
      if !sources.is_a?(::Array)
        contradictions << "must be an Array"
      elsif !sources.all? { |source| AlternateResourcePolicyEvaluator.consistent_source?(source) }
        contradictions << "must each have a finding that agrees with a known status"
      end
      return contradictions if alternate_resource_policy.nil?

      expected =
        begin
          AlternateResourcePolicyEvaluator.recorded_outcome_for(rule_type, self)
        rescue ArgumentError
          return contradictions << "cannot be checked against an unknown rule type"
        end
      unless [ outcome, reason ] == expected
        contradictions << "must give the recorded outcome and reason under the policy's rule type"
      end
      contradictions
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
