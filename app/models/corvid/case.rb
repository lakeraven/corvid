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
    LIFECYCLE_TRANSITIONS = {
      "intake" => %w[active_followup closed].freeze,
      "active_followup" => %w[closure closed].freeze,
      "closure" => %w[closed].freeze,
      "closed" => [].freeze
    }.freeze

    validates :patient_identifier, presence: true
    validates :lifecycle_status, inclusion: { in: LIFECYCLE_STATUSES }
    validate :lifecycle_starts_in_intake, on: :create
    validate :lifecycle_transition_allowed, on: :update

    before_validation :stamp_intake_at, on: :create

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
    # lifecycle_status. Unknown or nil targets, and unknown current values,
    # are false.
    def can_transition_lifecycle_to?(state)
      LIFECYCLE_TRANSITIONS.fetch(lifecycle_status, []).include?(state)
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
    def close!
      transition_lifecycle!("closed", closed_at: Time.current)
    end

    private

    # Re-reads the row FOR UPDATE so the transition is checked against the
    # persisted state, not a stale in-memory copy. A disallowed transition
    # raises ActiveRecord::RecordInvalid from the validation below and the
    # transaction rolls back. The forced change makes a self-transition
    # (e.g. close! on a closed case) go through the table too, where it is
    # rejected, instead of saving as a no-op.
    def transition_lifecycle!(target, **attributes)
      with_lock do
        lifecycle_status_will_change!
        update!(lifecycle_status: target, **attributes)
      end
      true
    end

    def stamp_intake_at
      self.intake_at = Time.current if intake_at.blank?
    end

    def lifecycle_starts_in_intake
      return if lifecycle_status == "intake"

      errors.add(:lifecycle_status, "must be intake when a case is created")
    end

    # Rows whose lifecycle_status did not change are not checked, so legacy
    # rows in any state stay saveable.
    def lifecycle_transition_allowed
      return unless lifecycle_status_changed?

      from = lifecycle_status_was
      return if LIFECYCLE_TRANSITIONS.fetch(from, []).include?(lifecycle_status)

      errors.add(:lifecycle_status, "cannot move from #{from.inspect} to #{lifecycle_status.inspect}")
    end
  end
end
