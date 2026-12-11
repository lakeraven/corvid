# frozen_string_literal: true

module Corvid
  # Optional metadata for one case or one PRC referral. The five metadata
  # attributes start nil: nil means "not recorded", and none of them has a
  # default. A value is never inferred from another field, and it is never
  # copied from the case onto the referral or from the referral onto the case.
  #
  # The engine only stores the record. It does not enforce or interpret it.
  # What OCAP or an agreement permits is for the tribe and a person to
  # decide. There is no FHIR or HL7 mapping yet.
  class DataGovernance < ::ActiveRecord::Base
    self.table_name = "corvid_data_governances"

    include TenantScoped

    # Same sets as the corvid_data_governances_*_check constraints.
    SOVEREIGNTY_FRAMEWORKS = %w[ocap tribal_irb ihs_standard].freeze
    DEIDENTIFICATION_METHODS = %w[expert_determination].freeze
    GOVERNABLE_TYPES = %w[Corvid::Case Corvid::PrcReferral].freeze

    belongs_to :governable, polymorphic: true

    normalizes :governing_authority, :governance_agreement_reference, :sovereignty_framework,
               :deidentification_method, :resolution_reference,
               with: ->(value) { value.strip.presence }

    validates :sovereignty_framework, inclusion: { in: SOVEREIGNTY_FRAMEWORKS }, allow_nil: true
    validates :deidentification_method, inclusion: { in: DEIDENTIFICATION_METHODS }, allow_nil: true
    validates :governable_type, inclusion: { in: GOVERNABLE_TYPES }
    validates :governable_id, uniqueness: { scope: :governable_type }
    validate :governable_in_same_tenant
    validate :governable_type_recordable

    # Recorded text stays out of inspect and logs.
    self.filter_attributes += %i[governing_authority governance_agreement_reference resolution_reference]

    private

    def governable_in_same_tenant
      return unless governable && tenant_identifier && governable.respond_to?(:tenant_identifier)
      return if governable.tenant_identifier == tenant_identifier

      errors.add(:governable, "must belong to the same tenant")
    end

    # Inclusion on governable_type reports there. The association reports it
    # too, so an unsupported record is an error on :governable.
    def governable_type_recordable
      return if GOVERNABLE_TYPES.include?(governable_type)

      errors.add(:governable, :inclusion)
    end
  end
end
