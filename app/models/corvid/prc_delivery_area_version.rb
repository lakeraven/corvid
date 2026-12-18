# frozen_string_literal: true

module Corvid
  # A program's PRC delivery area, versioned by the counties in force on a
  # date of service (42 CFR 136.22). A stored version is immutable except
  # that an open-ended range may be closed once by setting expires_on, and
  # destroy is refused. Nil expires_on means the range has no end date.
  # A before_update guard applies that rule on every callback path,
  # including update_attribute and save(validate: false). The only change
  # it allows is expires_on (and updated_at) from nil to a calendar date.
  # Inside the save transaction it re-reads expires_on under a row lock
  # scoped to the stored tenant. That tenant must be the current tenant,
  # and the only passing update is a first close, so a stale handle
  # cannot close the row twice and another tenant cannot write the row.
  # A missing tenant raises. When there are no changes the guard returns
  # without an error and no UPDATE is issued.
  #
  # Writes that skip that guard raise ActiveRecord::ReadOnlyRecord and
  # leave the row unchanged. Refused on an instance: touch (any
  # arguments), update_column, update_columns, and delete. The guard
  # covers this model's relation delegates and its subclasses' relation
  # delegates (scoped, unscoped, and association). The class delegates
  # through that relation: update_all, update_counters, upsert, and
  # upsert_all. increment! and decrement! write through update_counters,
  # and touch_all writes through update_all, so those are refused too.
  # toggle! still goes through save. Creating a row, insert, and
  # insert_all of new rows stay available. Relation and class delete_all
  # stay available; that is a known open item (test setup uses
  # unscoped.delete_all). Internal APIs (ActiveRecord::Relation.new(klass),
  # _update_record) and raw SQL are outside the model's reach.
  #
  # effective_on and expires_on must be a Date or a real ISO calendar date
  # (YYYY-MM-DD). DateTime, Time, integers, and any other value are
  # refused. Ordering and overlap are skipped when a date does not parse,
  # so an invalid value cannot raise on comparison. On create,
  # tenant_identifier must be the current tenant.
  #
  # No other version for the same tenant and program may have an inclusive
  # range that intersects this one. A nil expires_on means unbounded. Two
  # ranges [a1, b1] and [a2, b2] intersect when a1 <= (b2 || ∞) and
  # a2 <= (b1 || ∞). That one check runs on create and on update. Another
  # tenant or another program is a different area.
  class PrcDeliveryAreaVersion < ::ActiveRecord::Base
    self.table_name = "corvid_prc_delivery_area_versions"

    include TenantScoped
    include CalendarDate

    BASIS_KINDS = %w[cfr_136_22 federal_register_redesignation statutory_expansion].freeze
    FIPS = /\A\d{5}\z/
    MUTABLE_ON_UPDATE = %w[expires_on updated_at].freeze
    BYPASS_WRITE_MESSAGE =
      "PRC delivery area versions change only through save's first-close path".freeze

    validates :program_identifier, :basis_citation, :recorded_by_identifier, presence: true
    validates :basis_kind, inclusion: { in: BASIS_KINDS }
    validates :effective_on, :county_fips_codes, presence: true
    validate :county_fips_codes_are_unique_fips
    validate :dates_are_calendar_dates
    validate :expires_on_on_or_after_effective_on
    validate :no_overlapping_version
    validate :only_expires_on_may_change, on: :update
    validate :tenant_identifier_matches_context, on: :create

    scope :effective_on_date, lambda { |date|
      where(effective_on: ..date).where("expires_on IS NULL OR expires_on >= ?", date)
    }

    before_update :reject_forbidden_update
    before_destroy :reject_destroy

    # Relation writes do not run before_update. The installer prepends
    # on this model's relation delegates and, from inherited, on each
    # subclass's (scoped, unscoped, class via all, and association).
    # insert_all stays available. delete_all is a known open item.
    module RelationBypassGuard
      def self.refuse!
        raise ::ActiveRecord::ReadOnlyRecord, BYPASS_WRITE_MESSAGE
      end

      def update_all(...)
        RelationBypassGuard.refuse!
      end

      def update_counters(...)
        RelationBypassGuard.refuse!
      end

      def upsert(...)
        RelationBypassGuard.refuse!
      end

      def upsert_all(...)
        RelationBypassGuard.refuse!
      end
    end
    private_constant :RelationBypassGuard

    def self.inherited(subclass)
      super
      subclass.send(:install_relation_bypass_guard)
    end

    def self.install_relation_bypass_guard
      [
        ::ActiveRecord::Relation,
        ::ActiveRecord::AssociationRelation,
        ::ActiveRecord::Associations::CollectionProxy,
        ::ActiveRecord::DisableJoinsAssociationRelation
      ].each do |relation_class|
        relation_delegate_class(relation_class).prepend(RelationBypassGuard)
      end
    end
    private_class_method :install_relation_bypass_guard
    install_relation_bypass_guard

    def touch(...)
      RelationBypassGuard.refuse!
    end

    def update_column(...)
      RelationBypassGuard.refuse!
    end

    def update_columns(...)
      RelationBypassGuard.refuse!
    end

    def delete(...)
      RelationBypassGuard.refuse!
    end

    private

    def county_fips_codes_are_unique_fips
      codes = raw_county_fips_codes
      return if codes.nil? || (codes.is_a?(Array) && codes.empty?)
      return if codes.is_a?(Array) && unique_fips_codes?(codes)

      errors.add(:county_fips_codes, "must be unique five-digit county FIPS codes")
    end

    # The assigned array, not the cast one, so a non-String element is
    # invalid instead of being stored as its string form. A row loaded
    # back from PostgreSQL may present the list as text; that list was
    # already checked and is read through the cast value.
    def raw_county_fips_codes
      raw = county_fips_codes_before_type_cast
      return raw if raw.is_a?(Array)
      return county_fips_codes if persisted? && changed.exclude?("county_fips_codes")

      raw
    end

    def unique_fips_codes?(codes)
      codes.all? { |code| code.is_a?(String) && FIPS.match?(code) } && codes.uniq.size == codes.size
    end

    # before_type_cast, not the cast value. An invalid string becomes nil,
    # and a DateTime or Time becomes a Date, so the cast value would hide
    # the assignment. A loaded, unchanged column is already a Date.
    def dates_are_calendar_dates
      %i[effective_on expires_on].each do |attribute|
        raw = public_send(:"#{attribute}_before_type_cast")
        next if raw.nil? || self.class.calendar_date(raw)

        errors.add(attribute, "is not a valid date")
      end
    end

    def expires_on_on_or_after_effective_on
      start_on = calendar_effective_on
      end_on = calendar_expires_on
      return if start_on.nil? || end_on.nil? || end_on >= start_on

      errors.add(:expires_on, "must be on or after effective_on")
    end

    def no_overlapping_version
      start_on = calendar_effective_on
      return if program_identifier.blank? || start_on.nil?
      # An invalid expires_on is not an open range. Skip the comparison so
      # a non-date cannot raise against effective_on.
      return if !expires_on_before_type_cast.nil? && calendar_expires_on.nil?
      return unless overlapping_sibling?(start_on, calendar_expires_on)

      errors.add(:base, "overlaps another version for this program")
    end

    # This range is [a1, b1] and the sibling is [a2, b2]. They intersect
    # when a1 <= (b2 || ∞) and a2 <= (b1 || ∞). A nil end skips that side's
    # comparison because the end is unbounded.
    def overlapping_sibling?(start_on, end_on)
      scope = other_versions.where("expires_on IS NULL OR expires_on >= ?", start_on)
      scope = scope.where(effective_on: ..end_on) if end_on
      scope.exists?
    end

    def other_versions
      scope = self.class.where(program_identifier: program_identifier)
      persisted? ? scope.where.not(id: id) : scope
    end

    def only_expires_on_may_change
      (changed - MUTABLE_ON_UPDATE).each do |attribute|
        errors.add(attribute, "cannot be changed")
      end
      return unless changed.include?("expires_on")
      return if expires_on_in_database.nil?

      errors.add(:expires_on, "can only be set once")
    end

    def tenant_identifier_matches_context
      return if tenant_identifier == Corvid::TenantContext.current_tenant_identifier

      errors.add(:tenant_identifier, "must be the current tenant")
    end

    def calendar_effective_on
      self.class.calendar_date(effective_on_before_type_cast)
    end

    def calendar_expires_on
      self.class.calendar_date(expires_on_before_type_cast)
    end

    # The only update that passes is a first close of the current tenant's
    # row. The locked re-read is scoped to the stored tenant and refuses a
    # stale handle that still sees a nil expires_on after another save
    # already closed the row. No changes is not a write: partial update
    # issues no UPDATE, and updated_at is not stamped, so the early return
    # cannot persist a bypass.
    def reject_forbidden_update
      return if changed.empty?

      stored_expires_on = locked_expires_on_for_current_tenant
      return if stored_expires_on.nil? && closing_once?

      if stored_expires_on.is_a?(::Date)
        errors.add(:expires_on, "can only be set once")
      else
        errors.add(:base, "cannot be changed")
      end
      throw(:abort)
    end

    # nil when the current tenant's row is still open. A Date when that
    # row is already closed. false when the stored tenant is not the
    # current tenant, the locked row is missing, or its tenant differs.
    # require_tenant! raises when no tenant is set.
    def locked_expires_on_for_current_tenant
      current_tenant = Corvid::TenantContext.require_tenant!
      stored_tenant = tenant_identifier_in_database
      return false unless stored_tenant == current_tenant

      locked = locked_expires_on_and_tenant(stored_tenant)
      return false unless locked && locked[1] == current_tenant

      locked[0]
    end

    def locked_expires_on_and_tenant(stored_tenant)
      self.class.unscoped.where(id: id, tenant_identifier: stored_tenant).lock.pick(
        :expires_on, :tenant_identifier
      )
    end

    def closing_once?
      names = changed
      return false unless names.include?("expires_on")
      return false unless (names - MUTABLE_ON_UPDATE).empty?
      return false unless expires_on_in_database.nil?

      !calendar_expires_on.nil?
    end

    def reject_destroy
      errors.add(:base, "cannot be destroyed")
      throw :abort
    end
  end
end
