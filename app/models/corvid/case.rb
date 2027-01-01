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
  class Case < Corvid::ApplicationRecord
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

    # lifecycle_status is an enforced state machine (issue #507). A case is
    # created in intake and may only move along these edges; closed is
    # terminal. This is a separate axis from the `status` enum, which no
    # lifecycle transition reads or writes.
    #
    #   intake          -> active_followup | closed
    #   active_followup -> closure | closed
    #   closure         -> closed
    #   closed          -> (terminal)
    #
    # Fail closed: a current value missing from this table allows nothing.
    #
    # Closing requires a reason (owner decision on #507), so only close! can
    # close a case: a plain update or save never carries a reason and is
    # invalid when it moves lifecycle_status to closed. A reason must be a
    # String with at least one visible character. The reason is not yet
    # stored: it lives in memory for that one save only, and where it should
    # be kept is an open owner question.
    #
    # These rules hold under any validation context, not only :create and
    # :update, so a host saving with its own context cannot bypass them.
    LIFECYCLE_TRANSITIONS = {
      "intake" => %w[active_followup closed].freeze,
      "active_followup" => %w[closure closed].freeze,
      "closure" => %w[closed].freeze,
      "closed" => [].freeze
    }.freeze

    validates :patient_identifier, presence: true
    validates :lifecycle_status, inclusion: { in: LIFECYCLE_STATUSES }
    validates :care_setting, inclusion: { in: CARE_SETTINGS }, allow_nil: true
    validate :care_setting_shape
    validate :lifecycle_starts_in_intake
    validate :lifecycle_transition_allowed
    validate :closure_reason_given

    before_validation :stamp_intake_at, if: :new_record?
    before_update :stamp_closed_at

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

    # Resolve patient via the adapter (default Corvid.adapter). Returns a
    # Corvid::PatientReference or nil. The memo holds only the most recent
    # successful lookup (same adapter and a frozen copy of the identifier taken
    # before the lookup, so in-place mutation of the attribute misses the memo
    # and the adapter receives its own copy); any lookup that reaches
    # the adapter replaces it, or clears it on nil or an exception. Per ADR
    # 0003, the engine never persists patient PHI; this is in-memory only for
    # the request duration.
    def patient(adapter: Corvid.adapter)
      if @patient_memo_adapter.equal?(adapter) &&
         @patient_memo_identifier == patient_identifier &&
         !@patient_memo_result.nil?
        return @patient_memo_result
      end

      @patient_memo_adapter = nil
      @patient_memo_identifier = nil
      @patient_memo_result = nil

      key = patient_identifier.dup.freeze
      resolved = adapter.find_patient(key.dup)
      return resolved if resolved.nil?

      @patient_memo_adapter = adapter
      @patient_memo_identifier = key
      @patient_memo_result = resolved
    end

    # Display name, resolved through the adapter for the request duration only.
    # There is deliberately no cached fallback: ADR 0003's criterion is that a
    # corvid dump reveals no PHI, and a cached name is PHI at rest whether or
    # not a host elected to populate it. Without vault access this degrades to
    # a placeholder, which is the intended failure — a missing name is a
    # smaller problem than a name nobody meant to store.
    def display_name(adapter: Corvid.adapter)
      patient(adapter: adapter)&.display_name.presence || "Unknown Patient"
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

    LIFECYCLE_STATUSES.each do |state|
      define_method(:"lifecycle_#{state}?") { lifecycle_status == state }
    end

    # True only when the table lists +state+ as reachable from the current
    # in-memory lifecycle_status. Symbols are accepted. Unknown or nil targets,
    # and unknown current values, are false. This reads no row; a save checks
    # the persisted state again.
    def can_transition_lifecycle_to?(state)
      return false if state.nil?

      LIFECYCLE_TRANSITIONS.fetch(lifecycle_status, []).include?(state.to_s)
    end

    # intake -> active_followup. Requires intake: active_followup is listed
    # only under intake.
    def activate!
      transition_lifecycle!("active_followup")
    end

    # active_followup -> closure. Requires active_followup: closure is listed
    # only under active_followup.
    def begin_closure!
      transition_lifecycle!("closure")
    end

    # intake | active_followup | closure -> closed, stamping closed_at.
    # Raises on an already closed case and leaves closed_at as it was.
    #
    # +reason+ is required and must be a String with at least one visible
    # character. Anything else (nil, blank or invisible-only text, or a
    # non-String) is refused with ActiveRecord::RecordInvalid naming
    # :closure_reason, and the row and
    # instance are left as they were. The reason is checked for this save only
    # and is not stored anywhere yet; it is cleared whether the save succeeds
    # or fails, so a later save cannot reuse it.
    def close!(reason:)
      @closure_reason = reason
      transition_lifecycle!("closed", closed_at: Time.current)
    ensure
      @closure_reason = nil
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

    # Saves +target+ through update!, whose transaction runs
    # lifecycle_transition_allowed; that validation re-reads the row FOR
    # UPDATE and checks the edge against the persisted state, so a stale
    # in-memory copy cannot pass. There is deliberately no with_lock here:
    # it would take a second FOR UPDATE on the same row for no gain.
    #
    # The forced change makes a self-transition (e.g. close! on a closed
    # case) go through the table too, where it is rejected, instead of
    # saving as a no-op.
    #
    # On rejection the transaction rolls back, the instance is reloaded to
    # the persisted values (no unsaved changes left behind) and the same
    # ActiveRecord::RecordInvalid is re-raised; its record.errors still name
    # :lifecycle_status.
    #
    # Raises ActiveRecord::ActiveRecordError, before touching the database,
    # on a new record or one with unsaved changes: a transition saves only
    # the lifecycle columns' intent, and reloading after a rejection would
    # silently discard the caller's other edits. Save or discard them first.
    def transition_lifecycle!(target, **attributes)
      guard_clean_for_transition!
      lifecycle_status_will_change!
      update!(lifecycle_status: target, **attributes)
      true
    rescue ActiveRecord::RecordInvalid
      discard_rejected_transition
      raise
    end

    def guard_clean_for_transition!
      raise ActiveRecord::ActiveRecordError, "lifecycle transitions require a persisted case" unless persisted?
      return unless changed?

      raise ActiveRecord::ActiveRecordError,
            "lifecycle transitions require a case with no unsaved changes (unsaved: #{changed.join(", ")})"
    end

    # Restores the persisted values after a rejected transition. If the row
    # can no longer be read, falls back to the values loaded before the
    # attempt.
    def discard_rejected_transition
      reload
    rescue ActiveRecord::RecordNotFound
      restore_attributes
    end

    def stamp_intake_at
      self.intake_at = Time.current if intake_at.blank?
    end

    def lifecycle_starts_in_intake
      return unless new_record?
      return if lifecycle_status == "intake"

      errors.add(:lifecycle_status, "must be intake when a case is created")
    end

    # Closing stamps closed_at when the caller gave none. Runs after
    # validation, so a rejected change stamps nothing.
    def stamp_closed_at
      return unless lifecycle_status_changed? && lifecycle_closed?

      self.closed_at = Time.current if closed_at.blank?
    end

    # Rows whose lifecycle_status did not change are not checked, so legacy
    # rows in any state stay saveable.
    #
    # The edge is checked from the PERSISTED value, re-read with a row lock.
    # Validations run inside save's transaction, so the FOR UPDATE lock is
    # held until commit and a concurrent transition waits and then sees this
    # one's result. unscoped bypasses the TenantScoped default scope (which
    # raises without a tenant context); the primary key alone names the row.
    # Fail closed: if the row cannot be read, nothing is allowed.
    def lifecycle_transition_allowed
      return if new_record?
      return unless lifecycle_status_changed?

      from = persisted_lifecycle_status_for_update
      if from.nil?
        errors.add(:lifecycle_status, "cannot change: the current lifecycle state could not be determined")
        return
      end
      return if LIFECYCLE_TRANSITIONS.fetch(from, []).include?(lifecycle_status)

      errors.add(:lifecycle_status, "cannot move from #{from.inspect} to #{lifecycle_status.inspect}")
    end

    # Only close! supplies a reason, so closing through any other save fails,
    # whatever the validation context.
    def closure_reason_given
      return if new_record?
      return unless lifecycle_status_changed? && lifecycle_closed?
      return if visible_text?(@closure_reason)

      errors.add(:closure_reason, "is required: close a case with close!(reason:)")
    end

    # True only for a String that still has a character left after removing
    # whitespace (including no-break space) and invisible format characters
    # such as zero-width space and byte order mark. Text that cannot be read
    # in its encoding is refused.
    def visible_text?(value)
      return false unless value.is_a?(String) && value.valid_encoding?

      !value.gsub(/[[:space:]\p{Cf}]/, "").empty?
    rescue EncodingError
      false
    end

    def persisted_lifecycle_status_for_update
      self.class.uncached do
        self.class.unscoped.where(id: id_in_database).lock.pick(:lifecycle_status)
      end
    end
  end
end
