# frozen_string_literal: true

module Corvid
  # One recorded AI/AN cost-sharing exemption finding for a person (#439).
  # A row says that staff, from the evidence it references, recorded the
  # person as exempt or not_exempt for an effective period: effective_on
  # through effective_through, both inclusive. Only an explicit nil
  # effective_through is open-ended: a value assigned to either date that
  # does not cast to a Date (an unparseable or blank string, an Integer, a
  # Symbol) is refused at create, including under save(validate: false),
  # and is never stored as open-ended. This records a staff finding from evidence; it does not
  # decide who qualifies, and it is distinct from PRC eligibility.
  #
  # "unknown" is never stored. It is the absence of a row effective on the
  # day asked about, and it is never read as not_exempt. See status_on.
  #
  # Append-only. A later finding is a new row. A persisted row is read-only:
  # save, update, update_column(s), touch, destroy, delete, increment! and
  # decrement! raise ActiveRecord::ReadOnlyRecord, so a row can never be
  # edited or moved to another tenant through the instance. Relation- and
  # class-level SQL (insert, insert_all, upsert, upsert_all, update_all,
  # delete_all, class-level delete(id), update_counters) does not
  # instantiate records, so it bypasses these instance guards and the
  # tenant check below, as for the repo's other append-only models; the
  # database constraints still apply to what it writes.
  #
  # Supersession. Among the rows effective on a day, the one entered last
  # (highest id) wins: a correction is a new row, and it wins over the rows
  # before it whatever its recorded_at. recorded_at is informational (when
  # staff say the finding was made); it does not order findings. An
  # open-ended exempt row (nil effective_through) is therefore
  # ended only by a later not_exempt row effective on the day in question;
  # a later bounded exempt row does not end it, and once that bounded row's
  # period is over the open-ended row reads as exempt again.
  #
  # Tenant-scoped. TenantScoped prefills tenant_identifier from the tenant
  # context when the row is built. At save time the row is refused unless
  # its tenant_identifier equals the context then in force, including under
  # save(validate: false): a row built under one tenant and saved under
  # another is refused, not stored under either. A blank tenant_identifier
  # or a blank context is never a match.
  #
  # The id is the database's. Supersession is by id (entry order), so a
  # caller-assigned id on a new row could pin it above every later
  # correction or slip it below earlier rows. A new row with an id set is
  # refused, including under save(validate: false).
  #
  # Lookups ignore the caller's scope. status_on builds its query from
  # unscoped with an explicit tenant_identifier condition for the current
  # tenant context, so a chained relation, a scoping block or an unscoped
  # block can neither narrow what it reads nor widen it past the tenant.
  # A nil or blank tenant context raises MissingTenantContextError.
  class CostSharingExemption < ::ActiveRecord::Base
    self.table_name = "corvid_cost_sharing_exemptions"

    include TenantScoped

    # Same set as corvid_cost_sharing_exemptions_status_check. "unknown" is
    # deliberately absent: it is never a stored finding.
    STATUSES = %w[exempt not_exempt].freeze

    # Same rule as corvid_cost_sharing_exemptions_evidence_reference_check.
    EVIDENCE_REFERENCE_FORMAT = /[A-Za-z0-9]/

    # Same floor as corvid_cost_sharing_exemptions_recorded_at_check.
    RECORDED_AT_FLOOR = ::Time.utc(2000, 1, 1).freeze
    # How far ahead of now recorded_at may be, for clock skew.
    RECORDED_AT_SKEW = 5.minutes

    # The supported effective period. The database refuses +/-infinity
    # (corvid_cost_sharing_exemptions_effective_on_finite_check and
    # corvid_cost_sharing_exemptions_effective_through_finite_check).
    EFFECTIVE_DATES = %i[effective_on effective_through].freeze
    EFFECTIVE_DATE_RANGE = (::Date.new(2000, 1, 1)..::Date.new(9999, 12, 31)).freeze

    # The days status_on and PointOfCareBadge accept as on:.
    LOOKUP_DATE_RANGE = (::Date.new(1, 1, 1)..::Date.new(9999, 12, 31)).freeze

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
    validate :effective_dates_are_dates, if: :new_record?
    validate :effective_dates_within_range
    validate :effective_through_not_before_effective_on
    validate :tenant_matches_context, if: :new_record?
    validate :id_not_assigned_by_caller, if: :new_record?

    # Run even under save(validate: false).
    before_create :refuse_foreign_or_missing_tenant
    before_create :refuse_caller_assigned_id
    before_create :refuse_uncast_effective_dates

    # The status for person_identifier on the Date on. Fails closed: no row
    # for the person, or no row effective that day, is "unknown", never
    # "not_exempt". Among the rows effective that day, the one entered last
    # (highest id) wins; recorded_at does not order them.
    # Arguments are checked before any query; a bad one raises
    # ArgumentError with a fixed message that does not echo the value.
    # Any scope the caller chained or set is ignored; the read is confined
    # to the current tenant context (see lookup_tenant_identifier!).
    def self.status_on(person_identifier, on:)
      validate_lookup_arguments!(person_identifier, on)
      tenant = lookup_tenant_identifier!

      rows = unscoped.where(tenant_identifier: tenant, person_identifier: person_identifier)
      return Status.new(value: "unknown", reason: :no_record) unless rows.exists?

      row = rows
        .where("effective_on <= ?", on)
        .where("effective_through IS NULL OR effective_through >= ?", on)
        .order(id: :desc)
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
      raise ArgumentError, "on must be within 0001-01-01..9999-12-31" unless LOOKUP_DATE_RANGE.cover?(on)
    end

    # The tenant a lookup is confined to: the current tenant context, which
    # must be a non-blank String. Otherwise raises MissingTenantContextError,
    # as TenantScoped's default_scope does for a missing context. Shared with
    # PointOfCareBadge, whose lookups also start from unscoped.
    def self.lookup_tenant_identifier!
      tenant = Corvid::TenantContext.current_tenant_identifier
      return tenant if tenant.instance_of?(::String) && !tenant.strip.empty?

      raise Corvid::MissingTenantContextError, "current_tenant_identifier not set for #{name}"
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

    # Open-ended is an explicit nil only. A raw value that did not cast to a
    # Date (an unparseable or blank string casts to nil; an Integer or
    # Symbol is left uncast) is an error, never an open-ended period.
    def effective_dates_are_dates
      uncast_effective_dates.each do |field|
        errors.add(field, "must be a valid date (YYYY-MM-DD), or nil for open-ended effective_through")
      end
    end

    # Rows are append-only, so create is the only instance write path.
    def refuse_uncast_effective_dates
      throw(:abort) unless uncast_effective_dates.empty?
    end

    def uncast_effective_dates
      EFFECTIVE_DATES.reject do |field|
        read_attribute_before_type_cast(field).nil? || public_send(field).instance_of?(::Date)
      end
    end

    def effective_dates_within_range
      EFFECTIVE_DATES.each do |field|
        value = public_send(field)
        next unless value.instance_of?(::Date) # nil or uncast: presence or effective_dates_are_dates
        next if EFFECTIVE_DATE_RANGE.cover?(value)

        errors.add(field, "must be within 2000-01-01..9999-12-31")
      end
    end

    def effective_through_not_before_effective_on
      return unless effective_on.instance_of?(::Date) && effective_through.instance_of?(::Date)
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

    # Supersession is by id, so the id must come from the database.
    def id_not_assigned_by_caller
      errors.add(:id, "is assigned by the database and cannot be set") unless id.nil?
    end

    def refuse_caller_assigned_id
      throw(:abort) unless id.nil?
    end

    # A blank tenant or a blank context is no match.
    def tenant_belongs_to_context?
      context = Corvid::TenantContext.current_tenant_identifier
      tenant_identifier.instance_of?(::String) && !tenant_identifier.blank? &&
        context.instance_of?(::String) && !context.blank? &&
        tenant_identifier == context
    end
  end
end
