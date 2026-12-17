# frozen_string_literal: true

module Corvid
  # The core Case-domain record. Holds workflow state for a person's
  # authorization lifecycle. Per ADR 0003, no PHI is stored at rest:
  # patient details are resolved via the adapter, and free-text fields
  # are vault tokens (notes_token, conditions_token).
  #
  # patient_identifier is an opaque external token (per ADR 0001) — not
  # a Rails FK. Do NOT add belongs_to :patient.
  #
  # Care setting (#902): a Case declares where care happens. care_setting
  # "facility" needs a facility_identifier with a non-whitespace character
  # and no community; "community" needs a community_identifier (an opaque
  # host-owned token, ADR 0002) with a non-whitespace character and no
  # leading or trailing whitespace, and no facility. A NULL care_setting is
  # a legacy row that declared no setting. Whitespace means POSIX
  # [[:space:]] everywhere: validations, determination, SQL reads and the
  # database check. A setting is never inferred from the identifiers, and
  # missing or unknown setting data never widens to a tenant-wide answer:
  # care_setting_determination says :could_not_determine with a reason.
  #
  # Which reads return a community-setting Case: facility-filtered reads
  # (for_facility, outside_community and the facility-keyed Case lookups in
  # PriorAuthorizationApiService and AuthorizationWizard) never do.
  # for_community returns only the named community's Cases. Unfiltered
  # tenant reads (Case.all, Case.where, care_team.cases,
  # all_facilities_in_tenant) return every Case in the tenant, community
  # Cases included, as before. for_facility casts an Integer or Symbol
  # identifier to a String as before, matches a padded facility identifier
  # exactly, and returns nothing for nil, an Array, any other non-String, a
  # blank identifier or one with invalid encoding; for_community returns
  # nothing for a missing, blank, padded, invalid-encoding or non-String
  # identifier. Every read stays within the current tenant and
  # raises MissingTenantContextError without one.
  class Case < ::ActiveRecord::Base
    self.table_name = "corvid_cases"

    include TenantScoped
    include Determinable

    belongs_to :care_team, optional: true, class_name: "Corvid::CareTeam"
    has_many :prc_referrals, dependent: :destroy, class_name: "Corvid::PrcReferral"
    has_many :tasks, as: :taskable, dependent: :destroy, class_name: "Corvid::Task"
    has_many :case_programs, dependent: :destroy, class_name: "Corvid::CaseProgram"

    enum :status, { active: "active", inactive: "inactive", closed: "closed" }
    LIFECYCLE_STATUSES = %w[intake active_followup closure closed].freeze
    CARE_SETTINGS = %w[facility community].freeze

    # The one whitespace definition (POSIX [[:space:]]) shared by the
    # validations, the determination, the SQL reads and the database check.
    NON_SPACE = /[^[:space:]]/
    EDGE_SPACE = /\A[[:space:]]|[[:space:]]\z/
    NON_SPACE_SQL = "[^[:space:]]"

    # The answer to "where does this Case sit?". status is :facility,
    # :community or :could_not_determine; reason says why it could not.
    CareSettingDetermination = Data.define(:status, :reason) do
      def could_not_determine?
        status == :could_not_determine
      end
    end

    validates :patient_identifier, presence: true
    validates :lifecycle_status, inclusion: { in: LIFECYCLE_STATUSES }
    validates :care_setting, inclusion: { in: CARE_SETTINGS }, allow_nil: true
    validate :care_setting_shape

    scope :for_program, lambda { |code|
      joins(:case_programs).where(corvid_case_programs: { program_code: code })
    }
    scope :in_lifecycle, ->(status) { where(lifecycle_status: status) }

    class << self
      # True for a String with a non-whitespace character and no leading or
      # trailing whitespace: the only identifier a filtered read accepts.
      # A String that is not valid in its encoding is never usable.
      def usable_identifier?(identifier)
        identifier.is_a?(String) && identifier.valid_encoding? &&
          identifier.match?(NON_SPACE) && !identifier.match?(EDGE_SPACE)
      end

      # True for a String with a non-whitespace character: what counts as
      # a present facility for a facility setting and a legacy row. A String
      # that is not valid in its encoding is never present.
      def present_identifier?(identifier)
        identifier.is_a?(String) && identifier.valid_encoding? && identifier.match?(NON_SPACE)
      end

      # Cases in the named community, in the current tenant. A missing,
      # blank, padded or non-String identifier returns nothing.
      def for_community(identifier)
        tenant = Corvid::TenantContext.require_tenant!
        return none unless usable_identifier?(identifier)

        where(tenant_identifier: tenant, care_setting: "community", community_identifier: identifier)
      end

      # Overrides TenantScoped#for_facility for Case: the facility's Cases in
      # the current tenant, never a community-setting Case. An Integer or
      # Symbol identifier is cast to a String with to_s, as ActiveRecord's
      # string cast did before #902, and then follows the String rule. A
      # padded facility identifier matches exactly, padding included. nil, an
      # Array (which would otherwise become an IN list that can match NULL),
      # any other non-String, a blank identifier or one with invalid encoding
      # returns nothing.
      def for_facility(identifier)
        tenant = Corvid::TenantContext.require_tenant!
        identifier = identifier.to_s if identifier.is_a?(Integer) || identifier.is_a?(Symbol)
        return none unless present_identifier?(identifier)

        where(tenant_identifier: tenant, facility_identifier: identifier, care_setting: [ nil, "facility" ])
      end

      # Cases in the current tenant that are not in a community setting
      # (legacy NULL setting or "facility"). The base for facility-keyed
      # lookups, so they never attach to a community-setting Case. The
      # care_setting IN condition is not copied into find_or_create_by!
      # attributes, so a Case it creates has a NULL care_setting.
      def outside_community
        tenant = Corvid::TenantContext.require_tenant!

        where(tenant_identifier: tenant, care_setting: [ nil, "facility" ])
      end

      # Cases in the current tenant whose setting can be determined: a
      # declared facility or community setting, or a legacy row with a
      # present facility (one non-whitespace character, the same test as
      # legacy_setting_determination). Legacy rows with neither are
      # excluded.
      def with_determinable_setting
        tenant = Corvid::TenantContext.require_tenant!
        in_tenant = where(tenant_identifier: tenant)
        legacy_with_facility = in_tenant
          .where(care_setting: nil, community_identifier: nil)
          .where("#{quoted_table_name}.facility_identifier ~ ?", NON_SPACE_SQL)

        in_tenant.where(care_setting: CARE_SETTINGS).or(legacy_with_facility)
      end
    end

    # Resolve patient via adapter. Returns a Corvid::PatientReference or nil.
    # Per ADR 0003, the engine never persists patient PHI; this is in-memory
    # only for the request duration.
    def patient
      @patient ||= Corvid.adapter.find_patient(patient_identifier)
    end

    # Display name, resolved through the adapter for the request duration only.
    # There is deliberately no cached fallback: ADR 0003's criterion is that a
    # corvid dump reveals no PHI, and a cached name is PHI at rest whether or
    # not a host elected to populate it. Without vault access this degrades to
    # a placeholder, which is the intended failure — a missing name is a
    # smaller problem than a name nobody meant to store.
    def display_name
      patient&.display_name.presence || "Unknown Patient"
    end

    def program_case?
      case_programs.exists?
    end

    # Decides the Case's setting from its own attributes, by the same rules
    # as the validations and the database check. Never a tenant-wide answer.
    def care_setting_determination
      case care_setting
      when "community" then community_setting_determination
      when "facility" then facility_setting_determination
      when nil then legacy_setting_determination
      else could_not_determine("care setting is not a known setting")
      end
    end

    private

    def community_setting_determination
      return could_not_determine("community setting has no usable community identifier") unless usable_community_identifier?
      return could_not_determine("community setting also names a facility") unless facility_identifier.nil?

      CareSettingDetermination.new(status: :community, reason: nil)
    end

    def facility_setting_determination
      return could_not_determine("facility setting has no facility identifier") unless present_facility_identifier?
      return could_not_determine("facility setting also names a community") unless community_identifier.nil?

      CareSettingDetermination.new(status: :facility, reason: nil)
    end

    def legacy_setting_determination
      return could_not_determine("community identifier is present without a declared care setting") unless community_identifier.nil?
      return could_not_determine("no care setting declared and neither a facility nor a community identifier") unless present_facility_identifier?

      CareSettingDetermination.new(status: :facility, reason: nil)
    end

    def could_not_determine(reason)
      CareSettingDetermination.new(status: :could_not_determine, reason: reason)
    end

    def usable_community_identifier?
      self.class.usable_identifier?(community_identifier)
    end

    def present_facility_identifier?
      self.class.present_identifier?(facility_identifier)
    end

    def care_setting_shape
      case care_setting
      when "community"
        errors.add(:community_identifier, "must be present without surrounding whitespace for a community setting") unless usable_community_identifier?
        errors.add(:facility_identifier, "must be empty for a community setting") unless facility_identifier.nil?
      when "facility"
        errors.add(:facility_identifier, "must be present for a facility setting") unless present_facility_identifier?
        errors.add(:community_identifier, "must be empty for a facility setting") unless community_identifier.nil?
      when nil
        errors.add(:community_identifier, "requires a community care setting") unless community_identifier.nil?
      end
    end
  end
end
