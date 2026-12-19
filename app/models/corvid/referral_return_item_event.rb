# frozen_string_literal: true

module Corvid
  # corvid#1004: one step in a return item's status history. Append-only:
  # the item's current status is its latest event by id, never an edit.
  #
  # "received" needs evidence: an attached source document (an opaque token,
  # ADR 0003) and at least two distinct identifier KINDS a person matched to
  # the referral. Only the kinds are stored, never the identifier values. A
  # rejected document is not attached, so it carries a reason and no token or
  # match kinds; the other statuses carry no evidence at all. The same rules
  # are check constraints on the table.
  class ReferralReturnItemEvent < ::ActiveRecord::Base
    self.table_name = "corvid_referral_return_item_events"

    include TenantScoped

    # Same sets as the corvid_return_item_events_*_check constraints.
    STATUSES = %w[expected received accepted completed rejected].freeze
    REJECTION_REASONS = %w[wrong_patient illegible needs_resend].freeze
    IDENTIFIER_KINDS = %w[name date_of_birth medical_record_number address phone].freeze

    # Distinct identifier kinds a person must match before a document counts
    # as received.
    MINIMUM_MATCH_KINDS = 2

    # How far ahead of the server clock occurred_at may be, to allow for skew
    # between the recording device and the server.
    FUTURE_TOLERANCE = 5.minutes

    belongs_to :referral_return_item, class_name: "Corvid::ReferralReturnItem", inverse_of: :events

    validates :status, inclusion: { in: STATUSES }
    validates :occurred_at, presence: true
    validate :actor_identifier_not_blank
    validate :occurred_at_not_in_future
    validate :evidence_matches_status
    validate :item_in_same_tenant

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    private

    def actor_identifier_not_blank
      errors.add(:actor_identifier, :blank) if actor_identifier.to_s.strip.empty?
    end

    def occurred_at_not_in_future
      return if occurred_at.nil?

      errors.add(:occurred_at, "cannot be in the future") if occurred_at > Time.current + FUTURE_TOLERANCE
    end

    def evidence_matches_status
      case status
      when "received" then validate_received_evidence
      when "rejected" then validate_rejected_evidence
      else validate_no_evidence
      end
    end

    def validate_received_evidence
      errors.add(:source_document_token, :blank) if source_document_token.to_s.strip.empty?
      kinds = Array(match_identifier_kinds)
      unless kinds.all? { |k| IDENTIFIER_KINDS.include?(k) } && kinds.uniq.size >= MINIMUM_MATCH_KINDS
        errors.add(:match_identifier_kinds,
                   "must name at least #{MINIMUM_MATCH_KINDS} distinct kinds from #{IDENTIFIER_KINDS.join(', ')}")
      end
      errors.add(:rejection_reason, "must be blank unless rejected") unless rejection_reason.nil?
    end

    def validate_rejected_evidence
      errors.add(:rejection_reason, :inclusion) unless REJECTION_REASONS.include?(rejection_reason)
      errors.add(:source_document_token, "must be blank: a rejected document is not attached") unless source_document_token.nil?
      return if Array(match_identifier_kinds).empty?

      errors.add(:match_identifier_kinds, "must be empty: a rejected document is not attached")
    end

    def validate_no_evidence
      errors.add(:source_document_token, "must be blank unless received") unless source_document_token.nil?
      errors.add(:match_identifier_kinds, "must be empty unless received") unless Array(match_identifier_kinds).empty?
      errors.add(:rejection_reason, "must be blank unless rejected") unless rejection_reason.nil?
    end

    def item_in_same_tenant
      return unless referral_return_item && tenant_identifier
      return if referral_return_item.tenant_identifier == tenant_identifier

      errors.add(:referral_return_item, "must belong to the same tenant")
    end
  end
end
