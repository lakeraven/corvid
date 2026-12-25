# frozen_string_literal: true

module Corvid
  # One recorded life outcome for a case in a program (housed, returned to
  # homelessness, lost to contact, ...). Codes only: the program, the
  # outcome code, the day of the outcome, who recorded it, and where it came
  # from. There is no free-text column, so the table adds no new PHI surface
  # beyond the code and the date, which inspect and SQL bind logs filter.
  #
  # An outcome is recorded, never inferred. No row means the outcome is
  # unknown: for_case returns an empty relation, never a default outcome,
  # and nothing here derives an outcome from the case's status, its
  # enrollments, or the absence of rows.
  #
  # Recording an outcome never changes the case or its enrollments. It is
  # separate from Corvid::Determination and does not re-open a closed case.
  #
  # Permitted codes come from the program's vocabulary in ProgramRegistry.
  # An unregistered program, a program registered without a vocabulary, or
  # a case not enrolled in the program (in any enrollment status) permits
  # nothing. The case and the enrollment are both looked up in this row's
  # tenant, so a case from another tenant is refused with the same error as
  # a case that does not exist.
  #
  # outcome_on accepts a Date on the default reform (Date::ITALY) with no
  # fractional day, or an ISO-8601 calendar date string (YYYY-MM-DD) that
  # Date.valid_civil? accepts. A Time, a DateTime, a locale date, an
  # impossible day, or any other value is a validation error rather than
  # stored as a guess. It must fall on 2000-01-01 or later and not after
  # today.
  #
  # Append-only. A recorded outcome is never edited or deleted; corrections
  # are later work (corvid#332).
  class CaseOutcome < Corvid::ApplicationRecord
    self.table_name = "corvid_case_outcomes"

    include TenantScoped

    # Same set as corvid_case_outcomes_source_check.
    SOURCES = %w[staff_entry outcome_event].freeze

    # The earliest outcome_on accepted (also corvid_case_outcomes_outcome_on_check).
    # An earlier value is a mistyped or mis-parsed date, not an outcome this
    # system records.
    EARLIEST_ON = ::Date.new(2000, 1, 1).freeze

    # The only string form accepted for outcome_on. Other forms, such as
    # 06/01/2026, are ambiguous, and an impossible day such as 30 February
    # must not roll forward into a real date.
    ISO_DATE = /\A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})\z/

    # inspect reads this model's filter. SQL bind logging reads
    # ActiveRecord::Base.filter_attributes, registered at boot by the engine
    # with this same pair.
    FILTERED_ATTRIBUTES = %w[outcome_code outcome_on].freeze
    self.filter_attributes |= FILTERED_ATTRIBUTES

    # Optional at the association level so a missing case and a case from
    # another tenant are refused by one validation with one error.
    belongs_to :case, class_name: "Corvid::Case", optional: true

    validates :program_code, presence: true
    validates :recorded_by_identifier, presence: true
    validates :source, inclusion: { in: SOURCES }
    validate :case_in_same_tenant
    validate :case_enrolled_in_program
    validate :outcome_code_in_program_vocabulary
    validate :outcome_on_valid

    before_update { throw(:abort) }
    before_destroy { throw(:abort) }

    # The outcomes recorded for one case, oldest first (id breaks ties on
    # outcome_on). Filters by the case's own tenant and id explicitly, on top
    # of the tenant default scope, so a row naming this case under another
    # tenant never surfaces. An empty relation means nothing is recorded.
    def self.for_case(kase)
      raise ArgumentError, "a Corvid::Case is required" unless kase.is_a?(Corvid::Case)

      where(tenant_identifier: kase.tenant_identifier, case_id: kase.id).order(outcome_on: :asc, id: :asc)
    end

    # A Date on the default reform with no fractional day, or a real ISO
    # calendar date string. Anything else is nil so callers refuse it.
    def self.calendar_date(value)
      return value if value.instance_of?(::Date) && value.start == ::Date::ITALY && value.day_fraction.zero?
      return iso_calendar_date(value) if value.instance_of?(::String)

      nil
    end

    class << self
      private

      def iso_calendar_date(value)
        match = ISO_DATE.match(value)
        return if match.nil?

        year = match[:year].to_i
        month = match[:month].to_i
        day = match[:day].to_i
        return unless ::Date.valid_civil?(year, month, day)

        ::Date.new(year, month, day)
      end
    end

    private

    # The case must exist in this row's tenant (and, through the default
    # scope, the current tenant). The lookup is by id in the database rather
    # than trusting an in-memory object, and the error is the same whether
    # the case is missing or belongs to another tenant, so it reveals nothing
    # about other tenants.
    def case_in_same_tenant
      errors.add(:case, :required) unless case_resolved?
    end

    # Enrollment in any status counts. Looked up through CaseProgram by this
    # row's tenant and case id explicitly, so another case's enrollment or an
    # enrollment row carrying another tenant's identifier does not count.
    # Skipped when the case did not resolve: that is already the case error.
    def case_enrolled_in_program
      return if program_code.blank? || !case_resolved?

      enrolled = Corvid::CaseProgram.where(
        tenant_identifier: tenant_identifier, case_id: case_id, program_code: program_code
      ).exists?
      errors.add(:program_code, "is not a program this case is enrolled in") unless enrolled
    end

    # The vocabulary of an unregistered program, or of a program without
    # one, is empty, so every code is refused. There is no default code.
    def outcome_code_in_program_vocabulary
      if outcome_code.blank?
        errors.add(:outcome_code, :blank)
      elsif !Corvid::ProgramRegistry.outcome_codes(program_code).include?(outcome_code)
        errors.add(:outcome_code, "is not an outcome for this program")
      end
    end

    def outcome_on_valid
      raw = outcome_on_before_type_cast
      if raw.nil?
        errors.add(:outcome_on, :blank)
        return
      end

      date = accepted_outcome_on(raw)
      if date.nil?
        errors.add(:outcome_on, "is not a valid date")
      elsif date > ::Date.current
        errors.add(:outcome_on, "cannot be in the future")
      elsif date < EARLIEST_ON
        errors.add(:outcome_on, "is before 2000-01-01")
      end
    end

    # The raw value, when it is a calendar date the column stores as that
    # same day. A cast that disagrees with the raw value is refused.
    def accepted_outcome_on(raw)
      parsed = self.class.calendar_date(raw)
      return if parsed.nil?

      parsed if outcome_on == parsed
    end

    def case_resolved?
      return false if case_id.nil? || tenant_identifier.nil?

      Corvid::Case.where(id: case_id, tenant_identifier: tenant_identifier).exists?
    end
  end
end
