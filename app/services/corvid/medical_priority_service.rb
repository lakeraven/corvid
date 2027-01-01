# frozen_string_literal: true

module Corvid
  # Assigns medical priority to a PRC referral based on EHR clinical data.
  class MedicalPriorityService
    PRIORITIES = { emergent: 1, urgent: 2, routine: 3 }.freeze

    PRIORITY_NAMES = {
      1 => "Essential/Emergent",
      2 => "Urgent/Necessary",
      3 => "Routine/Justifiable"
    }.freeze

    FUNDING_SCORES = { 1 => 100, 2 => 75, 3 => 50 }.freeze

    class ReviewRefused < ArgumentError; end

    REVIEWABLE_STATUSES = %w[priority_assignment committee_review].freeze

    REVIEW_REFUSED_TENANT_MISMATCH = "no current tenant matches the referral"
    REVIEW_REFUSED_UNSAVED_CHANGES = "referral has unsaved changes"
    REVIEW_REFUSED_INVALID_PRIORITY = "priority must be 1, 2 or 3"
    REVIEW_REFUSED_MISSING_REVIEWER = "reviewer is missing"
    REVIEW_REFUSED_MISSING_RATIONALE = "rationale is missing"
    REVIEW_REFUSED_STATUS_NOT_REVIEWABLE = "referral status does not accept a review"

    # Result value object for assess
    PriorityResult = Struct.new(
      :priority_level, :priority_name, :priority_system,
      :funding_priority_score, :keywords_detected, :requires_review,
      keyword_init: true
    ) do
      def essential?
        priority_level == 1
      end

      def necessary?
        priority_level == 2
      end

      alias_method :requires_clinical_review?, :requires_review

      def to_h
        {
          priority_level: priority_level,
          priority_system: priority_system,
          priority_name: priority_name,
          funding_score: funding_priority_score,
          keywords_detected: keywords_detected || [],
          requires_review: requires_review
        }
      end
    end

    class << self
      def assign(prc_referral)
        sr = prc_referral.service_request
        return :unknown unless sr

        priority = compute_priority(sr)
        prc_referral.update!(
          medical_priority: priority,
          priority_system: "corvid_v1",
          automatic_medical_priority: priority
        )
        priority
      end

      def review(prc_referral, priority:, reviewer:, rationale:)
        refuse_unless_reviewable!(prc_referral, priority, reviewer, rationale)
        token = Corvid.vault_text_gateway.store(
          case_token: prc_referral.case_id.to_s,
          kind: :priority_review_rationale,
          text: rationale
        )
        persist_priority_review!(prc_referral, priority, reviewer, token)
        true
      end

      def assess(service_request)
        priority = compute_priority(service_request)
        PriorityResult.new(
          priority_level: priority,
          priority_name: PRIORITY_NAMES[priority] || "Unknown",
          priority_system: "corvid_v1",
          funding_priority_score: FUNDING_SCORES[priority] || 0,
          keywords_detected: [],
          requires_review: false
        )
      end

      private

      def refuse_unless_reviewable!(referral, priority, reviewer, rationale)
        raise ReviewRefused, REVIEW_REFUSED_UNSAVED_CHANGES if referral.has_changes_to_save?

        # Refuse a missing or mismatched tenant before reading the row, so
        # another tenant cannot learn a referral's status.
        tenant = Corvid::TenantContext.current_tenant_identifier
        raise ReviewRefused, REVIEW_REFUSED_TENANT_MISMATCH if tenant.blank? ||
          referral.tenant_identifier != tenant

        raise ReviewRefused, REVIEW_REFUSED_INVALID_PRIORITY unless priority.is_a?(Integer) && priority.between?(1, 3)
        raise ReviewRefused, REVIEW_REFUSED_MISSING_REVIEWER if ApproverIdentity.normalize(reviewer).nil?
        raise ReviewRefused, REVIEW_REFUSED_MISSING_RATIONALE if ApproverIdentity.normalize(rationale).nil?

        # Status is read from the persisted row so a stale instance cannot
        # review a referral the database has already authorized or denied.
        row = PrcReferral.unscoped.find_by(id: referral.id)
        raise ReviewRefused, REVIEW_REFUSED_TENANT_MISMATCH if row && row.tenant_identifier != tenant
        raise ReviewRefused, REVIEW_REFUSED_STATUS_NOT_REVIEWABLE unless row && REVIEWABLE_STATUSES.include?(row.status)
      end

      # Lock a fresh row rather than the caller's instance. with_lock reloads
      # that instance and drops cached associations; outside a tenant context
      # those then load nil and re-verification is skipped. After the write,
      # copy only the written keys onto the caller and clear those changes.
      def persist_priority_review!(referral, priority, reviewer, token)
        PrcReferral.transaction do
          row = PrcReferral.lock.find(referral.id)
          raise ReviewRefused, REVIEW_REFUSED_STATUS_NOT_REVIEWABLE unless REVIEWABLE_STATUSES.include?(row.status)

          attrs = review_attributes(row, priority, reviewer, token)
          row.update!(attrs)
          copy_written_review_attributes!(referral, row, attrs.keys)
        end
      end

      def copy_written_review_attributes!(referral, row, keys)
        written = keys.map(&:to_s)
        written.each { |key| referral[key] = row[key] }
        referral.clear_attribute_changes(written)
      end

      def review_attributes(row, priority, reviewer, token)
        automatic = row.automatic_medical_priority
        automatic = row.medical_priority if automatic.nil? && never_priority_reviewed?(row)
        {
          medical_priority: priority,
          priority_system: "corvid_v1",
          automatic_medical_priority: automatic,
          reviewed_medical_priority: priority,
          priority_reviewed_by_identifier: reviewer,
          priority_reviewed_at: Time.current,
          priority_review_rationale_token: token
        }
      end

      def never_priority_reviewed?(row)
        row.priority_reviewed_by_identifier.blank? &&
          row.priority_reviewed_at.blank? &&
          row.reviewed_medical_priority.nil? &&
          row.priority_review_rationale_token.blank?
      end

      def compute_priority(sr)
        return PRIORITIES[:emergent] if sr.emergent?
        return PRIORITIES[:urgent] if sr.urgent?

        sr.medical_priority_level || PRIORITIES[:routine]
      end
    end
  end
end
