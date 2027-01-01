# frozen_string_literal: true

module Corvid
  class PayerGap < Corvid::ApplicationRecord
    self.table_name = "corvid_payer_gaps"
    include TenantScoped

    STATUSES = %w[open closed unmatched].freeze
    VAULT_TOKEN = /\A[a-z]{2,4}_[A-Za-z0-9-]{1,128}\z/
    MEASURE = /\A[^[:space:]]{1,512}\z/
    FILTERED_ATTRIBUTES = %w[patient_identifier member_token].freeze
    self.filter_attributes |= FILTERED_ATTRIBUTES

    belongs_to :list, class_name: "Corvid::PayerGapList", foreign_key: :payer_gap_list_id, inverse_of: :gaps

    validates :measure_identifier, :member_token, :status, presence: true
    validate :gap_shapes
    before_validation :require_present_tenant
    before_validation :copy_scope_from_list
    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    def self.identifier?(value) = PayerGapList.identifier?(value)

    def read_attribute_for_validation(attr)
      value = super
      return nil if attr.to_sym == :tenant_identifier && value.is_a?(::String) && !PayerGapList.ascii_text?(value)

      value
    end

    private

    def raw(attr) = read_attribute_before_type_cast(attr)

    def require_present_tenant
      tenant = TenantContext.current_tenant_identifier || tenant_identifier
      return if tenant.is_a?(::String) && PayerGapList.ascii_text?(tenant) && !tenant.strip.empty?

      raise MissingTenantContextError, "current_tenant_identifier not set"
    end

    def copy_scope_from_list
      self.facility_identifier = list.facility_identifier if list && raw(:facility_identifier).nil?
    end

    def gap_shapes
      errors.add(:tenant_identifier, :invalid) unless self.class.identifier?(raw(:tenant_identifier) || tenant_identifier)
      errors.add(:tenant_identifier, :invalid) if tenant_identifier != TenantContext.current_tenant_identifier
      facility = raw(:facility_identifier)
      errors.add(:facility_identifier, :invalid) if facility && !self.class.identifier?(facility)
      errors.add(:measure_identifier, :invalid) unless PayerGapList.ascii_text?(raw(:measure_identifier)) && MEASURE.match?(raw(:measure_identifier).to_s)
      errors.add(:member_token, :invalid) unless PayerGapList.ascii_text?(raw(:member_token)) && VAULT_TOKEN.match?(raw(:member_token).to_s)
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
