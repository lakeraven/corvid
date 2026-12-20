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

    validates :patient_identifier, presence: true
    validates :lifecycle_status, inclusion: { in: LIFECYCLE_STATUSES }

    scope :for_program, lambda { |code|
      joins(:case_programs).where(corvid_case_programs: { program_code: code })
    }
    scope :in_lifecycle, ->(status) { where(lifecycle_status: status) }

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
  end
end
