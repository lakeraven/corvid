# frozen_string_literal: true

module Corvid
  # One recorded AI/AN cost-sharing exemption finding for a person (#439).
  # A row says that staff, from the evidence it references, recorded the
  # person as exempt or not_exempt for an effective period: effective_on
  # through effective_through, both inclusive. A nil effective_through is
  # open-ended. This records a staff finding from evidence; it does not
  # decide who qualifies, and it is distinct from PRC eligibility.
  #
  # "unknown" is never stored. It is the absence of a row effective on the
  # day asked about, and it is never read as not_exempt. See status_on.
  #
  # Append-only. A later finding is a new row. A persisted row is read-only:
  # save, update, update_column(s), touch, destroy, delete, increment! and
  # decrement! raise ActiveRecord::ReadOnlyRecord, so a row can never be
  # edited or moved to another tenant through the instance. Relation-level
  # update_all and delete_all bypass instances and are outside this guard,
  # as for the repo's other append-only models. Bulk insert through this
  # model (insert, insert_all, upsert_all) is refused rather than unguarded:
  # the create_with(tenant_identifier: nil) default scope below makes it
  # write a null tenant, which the NOT NULL on tenant_identifier rejects.
  #
  # Supersession. Among the rows effective on a day, the latest recorded_at
  # wins. An open-ended exempt row (nil effective_through) is therefore
  # ended only by a later not_exempt row effective on the day in question;
  # a later bounded exempt row does not end it, and once that bounded row's
  # period is over the open-ended row reads as exempt again.
  #
  # Tenant-scoped. A new row takes its tenant from the current tenant
  # context and is refused unless its tenant_identifier equals that
  # context, including under save(validate: false).
  class CostSharingExemption < ::ActiveRecord::Base
    self.table_name = "corvid_cost_sharing_exemptions"

    include TenantScoped

    # TenantScoped's default scope would pre-fill tenant_identifier on new.
    # Here a new row starts with none: the tenant is taken from the context
    # at validation, and before_create refuses a row whose tenant is unset
    # or not the context's, so save(validate: false) on a row that never
    # had a tenant fails closed instead of being stored under a guess. The
    # same create_with also makes insert / insert_all / upsert_all through
    # this model write a null tenant_identifier, which the NOT NULL refuses:
    # bulk insert is refused, not merely unguarded.
    default_scope { create_with(tenant_identifier: nil) }

    # Same set as corvid_cost_sharing_exemptions_status_check. "unknown" is
    # deliberately absent: it is never a stored finding.
    STATUSES = %w[exempt not_exempt].freeze

    # Same rule as corvid_cost_sharing_exemptions_evidence_reference_check.
    EVIDENCE_REFERENCE_FORMAT = /[A-Za-z0-9]/

    # Same floor as corvid_cost_sharing_exemptions_recorded_at_check.
    RECORDED_AT_FLOOR = ::Time.utc(2000, 1, 1).freeze
    # How far ahead of now recorded_at may be, for clock skew.
    RECORDED_AT_SKEW = 5.minutes

    # Identifiers whose raw assigned value must be an exact String. Same
    # non-blank rule as the *_identifier_check constraints.
    EXACT_IDENTIFIERS = %i[person_identifier recorded_by_identifier].freeze

    # Kept out of inspect.
    FILTERED_ATTRIBUTES = %w[person_identifier evidence_reference].freeze
    self.filter_attributes |= FILTERED_ATTRIBUTES

    # The exemption status for one person on one day. value is "exempt",
    # "not_exempt" or "unknown"; reason is :recorded, :no_record (no row
    # for the person at all) or :none_effective (rows exist, none effective
    # on the day). It carries no identifier.
    Status = ::Data.define(:value, :reason) do
      def exempt?
        value == "exempt"
      end
    end

    validates :person_identifier, presence: true
    validates :status, inclusion: { in: STATUSES }
    validates :effective_on, presence: true
    validates :evidence_reference, presence: true, format: { with: EVIDENCE_REFERENCE_FORMAT }
    validates :recorded_by_identifier, presence: true
    validates :recorded_at, presence: true
    validate :identifiers_are_exact_strings
    validate :recorded_at_within_bounds
    validate :effective_through_not_before_effective_on
    validate :tenant_matches_context, if: :new_record?

    # Runs even under save(validate: false).
    before_create :refuse_foreign_or_missing_tenant

    # The status for person_identifier on the Date on. Fails closed: no row
    # for the person, or no row effective that day, is "unknown", never
    # "not_exempt". Among the rows effective that day, the latest
    # recorded_at wins, and the highest id when two share that time.
    # Arguments are checked before any query; a bad one raises
    # ArgumentError with a fixed message that does not echo the value.
    def self.status_on(person_identifier, on:)
      validate_lookup_arguments!(person_identifier, on)

      rows = where(person_identifier: person_identifier)
      return Status.new(value: "unknown", reason: :no_record) unless rows.exists?

      row = rows
        .where("effective_on <= ?", on)
        .where("effective_through IS NULL OR effective_through >= ?", on)
        .order(recorded_at: :desc, id: :desc)
        .first
      return Status.new(value: "unknown", reason: :none_effective) if row.nil?

      Status.new(value: row.status, reason: :recorded)
    end

    # Shared with PointOfCareBadge so both refuse the same arguments.
    def self.validate_lookup_arguments!(person_identifier, on)
      unless person_identifier.instance_of?(::String) && !person_identifier.strip.empty?
        raise ArgumentError, "person_identifier must be a non-blank String"
      end
      raise ArgumentError, "on must be a whole Gregorian-reform Date" unless calendar_day?(on)
    end

    # A plain calendar day: exactly a Date (not a DateTime or Time), on the
    # default (Italian) calendar reform, with no fraction of a day.
    def self.calendar_day?(on)
      on.instance_of?(::Date) && on.start == ::Date::ITALY && on.day_fraction.zero?
    end

    def readonly?
      persisted? || super
    end

    # ActiveRecord's delete skips the readonly check; refuse it here.
    def delete
      refuse_if_persisted!

      super
    end

    # increment! and decrement! write through the class-level
    # update_counters, which skips the readonly check; refuse them here.
    def increment!(...)
      refuse_if_persisted!

      super
    end

    def decrement!(...)
      refuse_if_persisted!

      super
    end

    private

    def refuse_if_persisted!
      raise ::ActiveRecord::ReadOnlyRecord, "#{self.class.name} is append-only" if persisted?
    end

    # The raw assigned value, before the string type would coerce a Symbol
    # or Integer into a String.
    def identifiers_are_exact_strings
      EXACT_IDENTIFIERS.each do |field|
        raw = read_attribute_before_type_cast(field)
        next if raw.nil? # presence reports it

        next if raw.instance_of?(::String) && !raw.strip.empty? && raw == raw.strip

        errors.add(field, "must be a non-blank String with no surrounding whitespace")
      end
    end

    def recorded_at_within_bounds
      value = recorded_at
      return if value.nil? # presence reports it

      unless value.is_a?(::Time) || value.is_a?(::ActiveSupport::TimeWithZone)
        errors.add(:recorded_at, "must be a time")
        return
      end
      errors.add(:recorded_at, "cannot be before 2000-01-01 UTC") if value < RECORDED_AT_FLOOR
      errors.add(:recorded_at, "cannot be in the future") if value > ::Time.current + RECORDED_AT_SKEW
    end

    def effective_through_not_before_effective_on
      return if effective_on.nil? || effective_through.nil?
      return if effective_through >= effective_on

      errors.add(:effective_through, "cannot be before effective_on")
    end

    def tenant_matches_context
      return if tenant_belongs_to_context?

      errors.add(:tenant_identifier, "must match the current tenant context")
    end

    def refuse_foreign_or_missing_tenant
      throw(:abort) unless tenant_belongs_to_context?
    end

    def tenant_belongs_to_context?
      context = Corvid::TenantContext.current_tenant_identifier
      !tenant_identifier.nil? && !context.nil? && tenant_identifier == context
    end
  end
end
