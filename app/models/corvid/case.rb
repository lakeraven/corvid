# frozen_string_literal: true

module Corvid
  # The core Case-domain record. Holds workflow state for a person's
  # authorization lifecycle. Per ADR 0003, no PHI is stored at rest:
  # patient details are resolved via the adapter, and free-text fields
  # are vault tokens (notes_token, conditions_token).
  #
  # patient_identifier is an opaque external token (per ADR 0001) — not
  # a Rails FK. Do NOT add belongs_to :patient.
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
    validate :lifecycle_starts_in_intake
    validate :lifecycle_transition_allowed
    validate :closure_reason_given

    before_validation :stamp_intake_at, if: :new_record?
    before_update :stamp_closed_at

    scope :for_program, lambda { |code|
      joins(:case_programs).where(corvid_case_programs: { program_code: code })
    }
    scope :in_lifecycle, ->(status) { where(lifecycle_status: status) }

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
