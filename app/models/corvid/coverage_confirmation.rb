# frozen_string_literal: true

module Corvid
  # Audit row for one PRC coverage confirmation answered to an outside
  # facility (corvid#963). Written by CoverageConfirmationService for every
  # request it answers.
  #
  # Minimum necessary: who asked, which lookup path they used, the service
  # and date asked about, and the answer with its reason code. There is no
  # column for a patient name, date of birth, patient identifier or
  # authorization number, and none may be added. prc_referral_id is set only
  # when exactly one referral determined the answer.
  #
  # Append-only. Once persisted, a row is read-only: update, save and
  # destroy raise ActiveRecord::ReadOnlyRecord, and so do upsert and
  # upsert_all on the class.
  class CoverageConfirmation < ::ActiveRecord::Base
    self.table_name = "corvid_coverage_confirmations"

    include TenantScoped
    include ExplicitTenantInsert

    # Same sets as the corvid_coverage_confirmations check constraints.
    ANSWERS = %w[covered pending not_covered could_not_determine].freeze
    LOOKUP_METHODS = %w[authorization_number patient_and_date_of_birth unspecified].freeze
    # The reason codes CoverageConfirmationService answers with. A closed
    # set, so the column never holds free text; the
    # corvid_coverage_confirmations_reason_check constraint holds the same
    # set.
    REASONS = %w[
      authorized in_review denied deferred
      incomplete_request no_record ambiguous_match lookup_failed
      no_matching_service contradictory incomplete_authorization not_in_review
    ].freeze

    # Opaque caller identifiers and service codes only, never free text, so
    # a patient name cannot reach this append-only row. Same shapes as the
    # corvid_coverage_confirmations check constraints.
    IDENTIFIER_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9_.:\-]{0,63}\z/
    SERVICE_CODE_FORMAT = PrcReferralServiceLine::SERVICE_CODE_FORMAT
    # Same range as the corvid_coverage_confirmations_service_date_range_check
    # constraint.
    USABLE_DATES = PrcReferralServiceLine::USABLE_DATES

    belongs_to :prc_referral, class_name: "Corvid::PrcReferral", optional: true

    validates :requested_by_identifier, presence: true, format: { with: IDENTIFIER_FORMAT }
    validates :requesting_organization_identifier, presence: true, format: { with: IDENTIFIER_FORMAT }
    validates :service_code, format: { with: SERVICE_CODE_FORMAT }, allow_nil: true
    validates :service_date, inclusion: { in: USABLE_DATES }, allow_nil: true
    validates :reason, inclusion: { in: REASONS }
    validates :answer, inclusion: { in: ANSWERS }
    validates :lookup_method, inclusion: { in: LOOKUP_METHODS }

    # An upsert can overwrite an existing row through an id conflict, even
    # one in another tenant, so append-only evidence refuses it outright.
    # Insert-only bulk writes stay available.
    def self.upsert(*, **)
      raise ActiveRecord::ReadOnlyRecord, "#{name} is append-only; upsert is refused"
    end

    def self.upsert_all(*, **)
      raise ActiveRecord::ReadOnlyRecord, "#{name} is append-only; upsert_all is refused"
    end

    def readonly?
      persisted? || super
    end
  end
end
