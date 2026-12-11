# frozen_string_literal: true

module Corvid
  # Optional metadata for one case or one PRC referral. The five metadata
  # attributes start nil: nil means "not recorded", and none of them has a
  # default. A value is never inferred from another field, and it is never
  # copied from the case onto the referral or from the referral onto the case.
  # facility_identifier is the facility the row belongs to, not one of the
  # five metadata values. The row's facility is set from its record's facility
  # when the row is saved; it does not change when only the case or referral
  # is saved. A facility that differs from the governable is rejected.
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

    IDENTIFIER_ATTRIBUTES = %i[
      governing_authority_identifier
      governance_agreement_identifier
      resolution_identifier
    ].freeze

    # The engine owns the list so boot does not load this model.
    RECORDED_ATTRIBUTES = Corvid::Engine::DATA_GOVERNANCE_FILTER_PARAMETERS

    # Leading and trailing Unicode whitespace, plus U+200B, U+200C, U+200D,
    # U+2060, and U+FEFF. Inner characters are left for validation.
    RECORDED_EDGE_PATTERN =
      /\A[[:space:]\u200B\u200C\u200D\u2060\uFEFF]+|[[:space:]\u200B\u200C\u200D\u2060\uFEFF]+\z/
    # Printable ASCII, excluding space (U+0021 through U+007E). Length is a
    # separate check, and the database checks the same shape.
    IDENTIFIER_FORMAT = /\A[\x21-\x7E]+\z/

    # Strings are cast before normalising. Blank after stripping is nil.
    NORMALIZE_RECORDED = lambda { |value|
      value.to_s.gsub(RECORDED_EDGE_PATTERN, "").presence
    }.freeze

    # optional: true so a presence check does not constantize an unsupported
    # governable_type. Type and presence are validated below, on :governable.
    belongs_to :governable, polymorphic: true, optional: true

    normalizes(*RECORDED_ATTRIBUTES, with: NORMALIZE_RECORDED)

    validates :sovereignty_framework, inclusion: { in: SOVEREIGNTY_FRAMEWORKS }, allow_nil: true
    validates :deidentification_method, inclusion: { in: DEIDENTIFICATION_METHODS }, allow_nil: true
    validates :governable_id, uniqueness: { scope: :governable_type }

    IDENTIFIER_ATTRIBUTES.each do |attribute|
      validates attribute, length: { maximum: 255 }, allow_nil: true
      validates attribute, format: { with: IDENTIFIER_FORMAT }, allow_nil: true
    end

    validate :governable_stays_put
    validate :governable_is_recordable
    validate :governable_in_same_tenant
    validate :facility_matches_governable
    before_validation :follow_governable_facility

    # Inspect filters the five recorded attributes via filter_attributes.
    # The Corvid::Engine initializer corvid.filter_data_governance_parameters
    # appends those names to the host's config.filter_parameters before
    # active_record.set_filter_attributes copies that list onto
    # ActiveRecord::Base.filter_attributes. The SQL-log filter masks bind
    # parameters only. With prepared statements disabled, Active Record
    # inlines values into SQL text and Rails cannot filter them.
    self.filter_attributes += RECORDED_ATTRIBUTES

    private

    def governable_stays_put
      return unless persisted?
      return unless will_save_change_to_governable_type? || will_save_change_to_governable_id?

      errors.add(:governable, "cannot be changed")
    end

    def governable_is_recordable
      return if errors[:governable].any?
      return if supported_governable_type? && loaded_governable

      message = supported_governable_type? ? "must exist" : "is not a supported type"
      errors.add(:governable, message)
    end

    def governable_in_same_tenant
      return if errors[:governable].any?

      record = loaded_governable
      return unless record&.respond_to?(:tenant_identifier) && tenant_identifier
      return if record.tenant_identifier == tenant_identifier

      errors.add(:governable, "must belong to the same tenant")
    end

    # Unless this save changes facility_identifier, copy the governable's
    # current facility. An explicit change is left for the equality check,
    # including when the governable's facility is nil.
    def follow_governable_facility
      record = loaded_governable
      return unless record&.respond_to?(:facility_identifier)
      return if will_save_change_to_facility_identifier?

      self.facility_identifier = record.facility_identifier
    end

    def facility_matches_governable
      record = loaded_governable
      return unless record&.respond_to?(:facility_identifier)
      return if facility_identifier == record.facility_identifier

      errors.add(:facility_identifier, "does not match the governable facility")
    end

    def supported_governable_type?
      GOVERNABLE_TYPES.include?(governable_type)
    end

    # Reading the association constantizes governable_type. The guard keeps
    # an unsupported type, including Kernel or a missing constant, from being
    # loaded. Callers report that type error once and do not touch the
    # association.
    def loaded_governable
      return unless supported_governable_type?

      governable
    end
  end
end
