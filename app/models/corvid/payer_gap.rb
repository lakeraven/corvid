# frozen_string_literal: true

module Corvid
  # Stored status is what the payer said at receipt; read it through PayerGaps.current_for.
  class PayerGap < Corvid::ApplicationRecord
    self.table_name = "corvid_payer_gaps"
    include TenantScoped
    include PayerGapIdentifiers

    STATUSES = %w[open closed unmatched].freeze
    VAULT_TOKEN = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/
    MEASURE = /\A[!-~]{1,512}\z/
    self.filter_attributes |= %w[patient_identifier member_token]

    belongs_to :list, class_name: "Corvid::PayerGapList", foreign_key: :payer_gap_list_id, inverse_of: :gaps

    validates :measure_identifier, :member_token, :status, presence: true
    validate :gap_shapes
    before_validation :copy_scope_from_list

    private

    def copy_scope_from_list
      self.facility_identifier = list.facility_identifier if list && raw(:facility_identifier).nil?
    end

    def gap_shapes
      check_tenant_and_facility
      errors.add(:measure_identifier, :invalid) unless self.class.ascii_text?(raw(:measure_identifier)) && MEASURE.match?(raw(:measure_identifier).to_s)
      errors.add(:member_token, :invalid) unless self.class.ascii_text?(raw(:member_token)) && VAULT_TOKEN.match?(raw(:member_token).to_s)
      errors.add(:status, :inclusion) unless STATUSES.include?(raw(:status)) && STATUSES.include?(status)
      check_patient
      return unless list

      errors.add(:tenant_identifier, :invalid) if tenant_identifier != list.tenant_identifier
      errors.add(:facility_identifier, :invalid) if facility_identifier != list.facility_identifier
    end

    def check_patient
      patient = raw(:patient_identifier)
      if raw(:status) == "unmatched" || status == "unmatched"
        errors.add(:patient_identifier, :present) unless patient.nil?
      elsif patient.nil?
        errors.add(:patient_identifier, :blank)
      else
        errors.add(:patient_identifier, :invalid) unless self.class.identifier?(patient)
      end
    end
  end
end
