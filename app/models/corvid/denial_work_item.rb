# frozen_string_literal: true

module Corvid
  # Denial work item opened from a remittance. Assignment is one conditional UPDATE.
  class DenialWorkItem < Corvid::ApplicationRecord
    self.table_name = "corvid_denial_work_items"

    include TenantScoped
    include CurrencyImmutable

    STATUSES = %w[open closed].freeze
    OUTCOMES = %w[denied needs_human_review].freeze
    ASSIGNEE = /\A[A-Za-z0-9._-]{1,64}\z/
    CODE_SHAPE = /\A(?:(?:CO|PR|OA|PI|CR)-)?[A-Z]{0,2}\d{1,3}\z/

    class AssignmentRefused < StandardError; end

    belongs_to :claim_submission, class_name: "Corvid::ClaimSubmission"

    validates :status, inclusion: { in: STATUSES }
    validates :work_queue, presence: true
    validates :outcome, inclusion: { in: OUTCOMES }
    validates :remittance_digest, presence: true
    validate :claim_submission_in_same_tenant
    validate :adjustment_codes_shaped

    scope :open_in_queue, ->(queue) {
      where(status: "open", work_queue: queue.to_s).order(:created_at, :id)
    }

    def assign_to!(identifier)
      raise AssignmentRefused unless assignee?(identifier)

      updated = assign_open_row(identifier)
      raise AssignmentRefused unless updated == 1

      reload
    end

    private

    def assignee?(identifier)
      identifier.is_a?(::String) && ascii_text?(identifier) && ASSIGNEE.match?(identifier)
    rescue EncodingError, ArgumentError
      false
    end

    def ascii_text?(value)
      value.encoding.ascii_compatible? && value.valid_encoding?
    end

    def assign_open_row(identifier)
      self.class.where(id: id, tenant_identifier: tenant_identifier, status: "open")
        .where("assigned_to_identifier IS NULL OR assigned_to_identifier = ?", identifier)
        .update_all(assigned_to_identifier: identifier, updated_at: Time.current)
    end

    def claim_submission_in_same_tenant
      return unless claim_submission && tenant_identifier
      return if claim_submission.tenant_identifier == tenant_identifier

      errors.add(:claim_submission, "must belong to the same tenant")
    end

    def adjustment_codes_shaped
      Array(adjustment_codes).each do |code|
        errors.add(:adjustment_codes, "is invalid") unless code.is_a?(::String) && CODE_SHAPE.match?(code)
      end
    end
  end
end
