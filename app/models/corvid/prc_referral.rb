# frozen_string_literal: true

module Corvid
  # PRC referral state machine. Tracks the authorization workflow for a
  # ServiceRequest that lives in the EHR.
  #
  # referral_identifier is an opaque external token (per ADR 0001) — not
  # a Rails FK. Resolved via Corvid.adapter.find_referral.
  class PrcReferral < ::ActiveRecord::Base
    self.table_name = "corvid_prc_referrals"

    include TenantScoped
    include CurrencyImmutable
    include Determinable
    include AASM

    monetize :estimated_cost_cents, with_model_currency: :currency_iso, allow_nil: true

    # CHS approval status codes for EHR sync.
    # Engine-owned mapping — no dependency on EHR-side constants.
    # Deferred is absent here; a committed deferral syncs as CHS_STATUS_DEFAULT.
    # Cancelled has no code and is not synced.
    CHS_STATUS_MAP = { "authorized" => "A", "denied" => "D" }.freeze
    CHS_STATUS_DEFAULT = "P"
    # Authorize, deny, and defer only. In-progress states stay local.
    EHR_SYNCED_STATUSES = %w[authorized denied deferred].freeze

    belongs_to :case, class_name: "Corvid::Case"
    has_one :eligibility_checklist, dependent: :destroy, class_name: "Corvid::EligibilityChecklist"
    has_many :tasks, as: :taskable, dependent: :destroy, class_name: "Corvid::Task"
    has_many :alternate_resource_checks, dependent: :destroy, class_name: "Corvid::AlternateResourceCheck"
    has_many :committee_reviews, dependent: :destroy, class_name: "Corvid::CommitteeReview"
    # Fulfilment is a lifecycle distinct from authorization (see
    # Corvid::ReferralFulfilment) — no shared states with the `status` AASM
    # above, just its own append-only report trail hung off this referral.
    #
    # restrict, not destroy: the trail is the evidence that care was delivered.
    # Cascading a destroy through it would let deleting a referral rewrite the
    # record of what happened.
    has_many :fulfilment_reports, dependent: :restrict_with_error, class_name: "Corvid::ReferralFulfilmentReport"
    # restrict, not destroy: contact attempts are an append-only record of
    # follow-up, so a referral with attempts cannot be deleted from under them.
    has_many :contact_attempts, dependent: :restrict_with_error, class_name: "Corvid::ReferralContactAttempt"
    # restrict, not destroy: the outbox is the record of what was sent.
    has_many :referral_status_syncs, dependent: :restrict_with_error,
      class_name: "Corvid::ReferralStatusSync"
    # nullify, not destroy: a claim outlives the referral that occasioned it —
    # it has its own lifecycle with the payer and its own financial record.
    has_many :claim_submissions, dependent: :nullify, class_name: "Corvid::ClaimSubmission"

    validates :referral_identifier, presence: true
    validates :referral_identifier, uniqueness: { scope: [ :tenant_identifier, :facility_identifier ] }

    # MedicalPriorityService writes only this. Null until a priority is assigned.
    # Same set as corvid_prc_referrals_priority_system_check (ADR 0002).
    PRIORITY_SYSTEMS = %w[corvid_v1].freeze
    validates :priority_system, inclusion: { in: PRIORITY_SYSTEMS }, allow_nil: true

    # Both are instants (#503). A value without an explicit time of day would
    # otherwise be cast to midnight and could make a late notification look
    # timely, so only a whitelist is accepted: nil, a Time or TimeWithZone, an
    # ISO 8601 date-time string with a time of day (ISO_8601_DATE_TIME), or a
    # date/time select hash that includes hour and minute. Everything else is
    # refused rather than coerced. Checked only when the value was assigned
    # since the last load or save, so a persisted midnight timestamp is not
    # re-validated.
    NOTIFICATION_INSTANT_ATTRIBUTES = %i[service_start notification_date].freeze
    ISO_8601_DATE_TIME = /
      \A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})
      [T\x20]
      (?<hour>\d{2}):(?<minute>\d{2})(?::(?<second>\d{2})(?:\.\d+)?)?
      (?:Z|[+-]\d{2}:?\d{2})?\z
    /x
    MULTIPARAMETER_TIME_KEYS = (1..6).freeze
    validate :notification_instants_are_timestamps

    NOTIFICATION_INSTANT_ATTRIBUTES.each do |attr|
      # Records whether a hash (a date/time select) carried hour and minute
      # when it was assigned: casting fills absent ones in with zero.
      define_method(:"#{attr}=") do |value|
        @notification_instant_hashes ||= {}
        if value.is_a?(Hash)
          @notification_instant_hashes[attr] = [ value, multiparameter_time_with_time_of_day?(value) ]
        else
          @notification_instant_hashes.delete(attr)
        end
        super(value)
      end
    end

    # Referrals for a given patient. Joins the parent Case since the
    # patient_identifier lives there (the referral is case-scoped).
    # Eager-loads the case so callers iterating referrals don't N+1.
    scope :for_patient_identifier, ->(patient_identifier) {
      includes(:case).references(:case)
        .where(corvid_cases: { patient_identifier: patient_identifier })
    }

    # whiny_persistence pinned: aasm 6 flipped its default to true, which would
    # make a bang event on an invalid record raise instead of returning false.
    aasm column: :status, whiny_transitions: false, whiny_persistence: false do
      state :draft, initial: true
      state :submitted, :eligibility_review, :management_approval, :alternate_resource_review
      state :priority_assignment, :committee_review, :exception_review
      state :authorized, :denied, :deferred, :cancelled

      # Runs after a transition is chosen and before it is saved, for both
      # bang events and non-bang events later saved with save!. Creating a
      # row already in a terminal status, or update!(status:), is not an
      # event and does not mark a publication. The mark is kept only while
      # the change is still the AASM one: status differs from the database,
      # equals the marked state, and no status rewrite has replaced it.
      # update_columns and update_column drop it when they write status.
      # reload, restore_attributes, and dup drop it too.
      after_all_transitions :mark_pending_referral_publication

      event :submit do
        transitions from: :draft, to: :submitted
      end

      event :begin_eligibility_review do
        transitions from: :submitted, to: :eligibility_review,
                    after: :auto_populate_checklist
      end

      # Management approval is blocked while an exception that needs review
      # (late or missing emergency notification) has no recorded approval.
      event :request_management_approval do
        transitions from: :eligibility_review, to: :management_approval,
                    guards: [ :checklist_items_except_approval_complete?, :exception_review_cleared? ]
      end

      # The same exception-review gate (exception_review_cleared?) is a
      # transition guard on every later approval and authorization edge:
      # approve_management, verify_alternate_resources, both
      # complete_priority_assignment transitions, and authorize. It is a
      # guard, so may_<event>? is false while a review is pending. Cancel,
      # deny, defer, return and reject are not gated.

      # Exception review is entered explicitly from eligibility review when a
      # late or missing emergency notification needs review. It leaves on a
      # recorded approval back to eligibility review, or on denial to denied.
      event :begin_exception_review do
        transitions from: :eligibility_review, to: :exception_review,
                    guard: :exception_review_pending?
      end

      event :complete_exception_review do
        transitions from: :exception_review, to: :eligibility_review,
                    guard: :exception_approved_recorded?
      end

      event :approve_management do
        transitions from: :management_approval, to: :alternate_resource_review,
                    guards: [ :approver_distinct_from_submitter?, :exception_review_cleared? ],
                    after: :record_management_approval
      end

      # Manager returns an incomplete/incorrect determination for correction.
      # Sends the referral back to eligibility_review; approval stays unset.
      event :reject_management, after: :record_management_rejection do
        transitions from: :management_approval, to: :eligibility_review
      end

      # An eligibility item edited after approval invalidates that approval —
      # the referral drops back to eligibility_review and must be re-approved
      # before it can advance toward authorization (approve-then-alter guard).
      event :return_to_eligibility_review do
        transitions from: [ :alternate_resource_review, :priority_assignment, :committee_review, :exception_review ],
                    to: :eligibility_review
      end

      # Re-verify in the event callback, not the guard. Guards are pure and
      # may_? would otherwise hit the payer on every check. AASM still runs
      # that callback when no transition leaves the current state, so each
      # callback checks from-states (ignoring guards) before any payer call.
      event :verify_alternate_resources, before: :reverify_before_verify_alternate_resources do
        transitions from: :alternate_resource_review, to: :priority_assignment,
                    guards: [ :alternate_resources_exhausted?, :exception_review_cleared? ]
      end

      event :complete_priority_assignment, before: :reverify_before_complete_priority_assignment do
        transitions from: :priority_assignment, to: :committee_review,
                    guards: [ :requires_committee?, :exception_review_cleared? ]
        transitions from: :priority_assignment, to: :authorized,
                    guards: [ :alternate_resources_exhausted?, :exception_review_cleared? ]
      end

      event :authorize, before: :reverify_before_authorize do
        transitions from: [ :priority_assignment, :committee_review ], to: :authorized,
                    guards: [ :alternate_resources_exhausted?, :exception_review_cleared? ]
      end

      event :mark_denied do
        transitions from: [ :eligibility_review, :exception_review, :priority_assignment, :committee_review ], to: :denied
      end

      event :mark_deferred, after: :record_deferred_determination do
        transitions from: [ :priority_assignment, :committee_review ], to: :deferred
      end

      # Cancellation is only valid while the referral is still in flight. The
      # four terminal states (authorized, denied, deferred, cancelled) are
      # genuine end states, so cancel omits them from its `from:` list —
      # otherwise a cancelled referral could be cancelled again (self-loop) and
      # the terminals would not be true end states.
      event :cancel do
        transitions from: %i[draft submitted eligibility_review management_approval
                             alternate_resource_review priority_assignment
                             committee_review exception_review],
                    to: :cancelled
      end
    end

    # The AASM callback marks authorize, deny, or defer. before_save
    # captures that mark, the tenant, and the provenance snapshot while
    # the change is still unsaved. after_save registers the commit and
    # rollback pair, and it runs only after the row is persisted, so a
    # later before_save that aborts does not leave a sync registered on
    # an outer transaction. Commit publishes once, inside the captured
    # tenant. A plain status write never marks a publication. In-progress
    # states are not synced. Cancelled has no CHS code and is not synced.
    # Rollback does not publish; it puts the mark back so a later save
    # of the same transition publishes once.
    before_save :capture_referral_publication
    after_save :register_referral_publication

    # Both read the database rather than a loaded association, so attempts
    # recorded after this referral was loaded are counted.
    def contact_attempt_count
      contact_attempts.count
    end

    # nil when no attempt is recorded: absence of an attempt is never a
    # default outcome. A corrected attempt is superseded by its correction,
    # so only attempts no other attempt corrects are considered, latest by
    # attempted_at. The count above still includes every attempt.
    def latest_contact_outcome
      contact_attempts.not_superseded.reverse_chronological.pick(:outcome)
    end

    def service_request
      @service_request ||= Corvid.adapter.find_referral(referral_identifier) if referral_identifier.present?
    end

    # 42 CFR 136.61 — PRC pays last. True only when every alternate resource
    # is unavailable and current for today. A referral has no date of service;
    # the authorization date is the decision date.
    def alternate_resources_exhausted?
      AlternateResourceCheck.all_exhausted?(self, date_of_service: Date.current, as_of: Time.current)
    end

    # Refresh checks that are not current for the authorization date when
    # authorize can leave this state (priority_assignment or
    # committee_review). Cancelled, denied, draft, and any other state are
    # refused without a payer call. Event callbacks use reverify_for_event
    # for the same from-state rule. Returns true so an AASM before-callback
    # does not abort; the guard decides.
    #
    # Per ADR 0005, services inject adapter:. This model method still
    # defaults to Corvid.adapter (#264). CommitteeReviewSyncService passes
    # its injected adapter so re-verification does not use the global.
    def reverify_alternate_resources_for_decision(adapter: Corvid.adapter)
      refresh_stale_alternate_resources(adapter: adapter) if event_can_leave_state?(:authorize)
      true
    end

    # Sorted reasons authorization is refused. Resource type and status only;
    # patient, payer, and policy data never appear here (ADR 0003).
    def authorization_blockers
      by_type = alternate_resource_checks.reload.index_by(&:resource_type)
      AlternateResourceCheck::RESOURCE_TYPES.filter_map do |type|
        blocker_for(type, by_type[type])
      end.sort
    end

    # Why a committee approval must not authorize. An authorized
    # referral is already consistent with the approval, so a retried
    # sync may proceed. A state authorize cannot leave is named alone,
    # including draft, cancelled, and denied, even when checks are
    # stale — apply and sync refuse those without a payer call. From
    # priority_assignment or committee_review, open alternate resources
    # are authorization_blockers, same strings and order (ADR 0003).
    def committee_approval_blockers
      return [] if authorized?
      return [ "referral: #{status}" ] unless event_can_leave_state?(:authorize)
      return authorization_blockers unless alternate_resources_exhausted?
      return [] if may_authorize?

      [ "referral: #{status}" ]
    end

    def requires_committee?
      # Money's `>=` is currency-aware (raises across mismatched currencies);
      # the threshold is a numeric (USD-equivalent dollar amount) by
      # convention, so coerce Money → BigDecimal-of-dollars for comparison.
      CommitteeEligibilityPolicy.new(
        cost: service_request&.estimated_cost || estimated_cost,
        priority: medical_priority,
        flagged: flagged_for_review?,
        threshold: -> { committee_threshold }
      ).required?
    end

    def committee_threshold
      CommitteeEligibilityPolicy.site_threshold
    end

    # Transient attribute for the manager who approved. Set before
    # firing approve_management, read by the after callback.
    attr_writer :pending_approval_by

    def pending_approval_by
      @pending_approval_by
    end

    def pending_approval_by!
      @pending_approval_by or raise ArgumentError,
        "pending_approval_by must be set before approve_management!"
    end

    def checklist_items_except_approval_complete?
      eligibility_checklist&.items_except_approval_complete? || false
    end

    # Dual control: the approving manager must not be the person who
    # submitted the referral. When no submitter was recorded (legacy /
    # system-submitted referrals) the check is a no-op.
    def approver_distinct_from_submitter?
      return true if submitted_by_identifier.blank?
      # During the permitted-events check (e.g. rendering available
      # transitions) the approver isn't known yet — offer the transition and
      # enforce dual control when it actually fires, once the caller has set
      # pending_approval_by. Firing without it still raises via
      # pending_approval_by! in record_management_approval.
      return true if pending_approval_by.blank?

      pending_approval_by != submitted_by_identifier
    end

    def management_approved?
      eligibility_checklist&.management_approved || false
    end

    # Transient attributes for a management rejection (return-for-correction).
    attr_accessor :rejecting_by, :rejection_reason

    # Called by the checklist when a non-approval eligibility item changes
    # after approval — invalidates the approval by returning to review.
    def reopen_for_eligibility_change!
      if may_return_to_eligibility_review?
        Corvid::ReferralWorkflow.new(self).fire!(:return_to_eligibility_review)
      end
    end

    # ----------------------------------------------------------------
    # RCIS-first caching (ported from the predecessor app)
    # ----------------------------------------------------------------

    CACHE_STALENESS_THRESHOLD_HOURS = 1

    # -- medical priority caching ------------------------------------------

    def medical_priority_cache_stale?
      return true if medical_priority_cached_at.blank?

      medical_priority_cached_at < CACHE_STALENESS_THRESHOLD_HOURS.hours.ago
    end

    def cached_medical_priority
      rcis_priority = service_request&.medical_priority_level

      if rcis_priority.present?
        refresh_medical_priority_cache!(rcis_priority)
        rcis_priority
      else
        medical_priority
      end
    end

    def refresh_medical_priority_from_rcis!
      @service_request = nil

      rcis_priority = service_request&.medical_priority_level

      if rcis_priority.present?
        refresh_medical_priority_cache!(rcis_priority)
        true
      else
        false
      end
    end

    # -- authorization number caching --------------------------------------

    def authorization_number_cache_stale?
      return true if authorization_number_cached_at.blank?

      authorization_number_cached_at < CACHE_STALENESS_THRESHOLD_HOURS.hours.ago
    end

    def cached_authorization_number
      rcis_auth = service_request&.identifier

      if rcis_auth.present?
        refresh_authorization_number_cache!(rcis_auth)
        rcis_auth
      else
        authorization_number
      end
    end

    def refresh_authorization_number_from_rcis!
      @service_request = nil

      rcis_auth = service_request&.identifier

      if rcis_auth.present?
        refresh_authorization_number_cache!(rcis_auth)
        true
      else
        false
      end
    end

    # ----------------------------------------------------------------
    # 72-hour notification rules (ported from the predecessor app)
    # ----------------------------------------------------------------

    #
    # Lateness is the delay between the start of the emergency care and the
    # notification (42 CFR 136.24): notification_date - service_start,
    # compared in seconds with the grace period. It does not depend on when
    # the referral is worked or on Time.zone. A missing or impossible
    # timestamp cannot be determined and is never timely.

    # True only when an emergency notification is determined timely.
    def notification_within_72_hours?
      return true unless emergency_flag?

      notification_status == "timely"
    end

    # not_required (non-emergency), missing (a timestamp is absent),
    # indeterminate (the ordering is impossible or the delay could not be
    # computed), timely, or late.
    def notification_status
      return "not_required" unless emergency_flag?

      notification_timing
    end

    # Hours from the start of care to the notification, as a Float. Nil when
    # either timestamp is missing. Negative when the notification precedes
    # the care (that ordering is indeterminate, never timely).
    def notification_delay_hours
      seconds = notification_delay_seconds
      seconds && (seconds / 3600).to_f
    end

    # The age of the notification in whole hours. Informational only: it
    # does not decide lateness.
    def hours_since_notification
      return nil unless notification_date
      ((Time.current - notification_date) / 1.hour).round
    end

    def notification_grace_period
      Corvid.adapter.get_site_params&.dig(:notification_grace_period) || 72
    end

    # Any emergency notification not determined timely needs review: late,
    # missing, and indeterminate alike.
    def requires_exception_review?
      return false unless emergency_flag?

      notification_status != "timely"
    end

    # Only an explicit true is an approval; nil (not reviewed) and false
    # (denied) are not.
    def exception_approved_recorded?
      exception_approved == true
    end

    def exception_review_pending?
      requires_exception_review? && !exception_approved_recorded?
    end

    def exception_review_cleared?
      !exception_review_pending?
    end

    def document_late_notification!(reason:, documented_by:)
      update!(
        late_notification_reason_token: Corvid.vault_text_gateway.store(
          case_token: self.case&.id&.to_s || "unknown",
          kind: :reason,
          text: reason
        ),
        late_notification_documented_at: Time.current,
        late_notification_documented_by_identifier: documented_by
      )
    end

    # Raised when an approval reaches a referral already in a terminal status.
    class ExceptionReviewNotOpen < StandardError; end

    TERMINAL_STATUSES = %w[authorized denied deferred cancelled].freeze

    # The vault token is stored before the lock, so a StoreError leaves
    # the referral unchanged. with_lock reloads the row, so the terminal
    # check and the exit use the current status, not a stale instance.
    # The approval and the exit share one savepoint; a failed exit rolls
    # both back. A raise leaves the in-memory record stale, so reload it
    # and re-raise the original.
    def approve_exception_review!(rationale:, approved_by:)
      raise ArgumentError, "approved_by is required" if approved_by.blank?

      rationale_token = Corvid.vault_text_gateway.store(
        case_token: self.case&.id&.to_s || "unknown",
        kind: :rationale,
        text: rationale
      )
      begin
        with_lock(requires_new: true) do
          if TERMINAL_STATUSES.include?(status)
            raise ExceptionReviewNotOpen, "referral is #{status}; exception review is closed"
          end

          update!(
            exception_approved: true,
            exception_rationale_token: rationale_token,
            exception_reviewed_at: Time.current,
            exception_reviewed_by_identifier: approved_by
          )
          if exception_review? &&
             !Corvid::ReferralWorkflow.new(self).fire!(:complete_exception_review)
            raise ActiveRecord::RecordNotSaved.new("complete_exception_review could not be saved", self)
          end
        end
      rescue StandardError => error
        begin
          reload
        rescue ActiveRecord::ActiveRecordError
          # Ignore a reload failure; the database is already rolled back.
        end
        raise error
      end
      true
    end

    # Both vault tokens are resolved before any database write, so a
    # StoreError cannot roll a savepoint back after this instance's
    # attributes were applied. The update and the denied determination
    # then share a savepoint; the determination is recorded with the
    # token stored for a denied outcome that has no reasons.
    # mark_denied stays outside that savepoint so its own transition
    # transaction is unchanged. A raise inside the savepoint leaves the
    # in-memory record stale, so reload it and re-raise the original.
    def deny_exception_review!(rationale:, denied_by:)
      rationale_token = Corvid.vault_text_gateway.store(
        case_token: self.case&.id&.to_s || "unknown",
        kind: :rationale,
        text: rationale
      )
      denial_token = Corvid.vault_text_gateway.store(
        case_token: id.to_s,
        kind: :reason,
        text: "Denied"
      )
      begin
        transaction(requires_new: true) do
          update!(
            exception_approved: false,
            exception_rationale_token: rationale_token,
            exception_reviewed_at: Time.current,
            exception_reviewed_by_identifier: denied_by
          )
          record_determination!(
            outcome: "denied",
            decision_method: "staff_review",
            determined_by_identifier: denied_by,
            reasons_token: denial_token
          )
        end
      rescue StandardError => error
        begin
          reload
        rescue ActiveRecord::ActiveRecordError
          # Ignore a reload failure; the database is already rolled back.
        end
        raise error
      end
      if may_mark_denied?
        Corvid::ReferralWorkflow.new(self).fire!(:mark_denied)
      end
    end

    # A direct status write is not an AASM event. The write that lands
    # on the marked state is the AASM change. A later write that leaves
    # that state is a rewrite, and the mark cannot survive it. Assigning
    # the marked state again, with no rewrite in between, is still that
    # transition.
    def status=(value)
      note_referral_status_rewrite(value)
      super
      discard_pending_referral_publication_unless_current
    end

    def write_attribute(attr_name, value)
      note_referral_status_rewrite(value) if attr_name.to_s == "status"
      super
      discard_pending_referral_publication_unless_current if attr_name.to_s == "status"
    end

    # update_column calls update_columns. Both skip status= and
    # write_attribute, so a status write here drops the mark itself.
    # Otherwise a later update!(status:) would publish the stale event.
    def update_columns(attributes)
      wrote_status = attributes.key?(:status) || attributes.key?("status")
      result = super
      drop_referral_publication_mark if wrote_status
      result
    end

    def reload(...)
      super.tap { reset_referral_publication_mark }
    end

    # dup copies instance variables, including a mark left by an unsaved
    # event. The copy is a new row and must not publish that event.
    def initialize_dup(other)
      super
      reset_referral_publication_mark
    end

    def restore_attributes(...)
      super
      discard_pending_referral_publication_unless_current
    end

    private

    def capture_referral_publication
      discard_pending_referral_publication_unless_current
      pending = @pending_referral_publication
      @referral_publication_to_register = nil
      return if pending.nil?

      @referral_publication_to_register = referral_publication_payload(pending)
    end

    def register_referral_publication
      captured = @referral_publication_to_register
      @referral_publication_to_register = nil
      return if captured.nil?

      pending, provenance_entities, tenant = captured
      @pending_referral_publication = nil
      return unless status.to_s == pending

      hold_referral_publication(pending, provenance_entities, tenant)
    end

    def referral_publication_payload(pending)
      entities = authorization_provenance_entities if pending == "authorized"
      [ pending, entities, Corvid::TenantContext.current_tenant_identifier ]
    end

    # Registered from after_save on the transaction that holds this save.
    # Commit publishes. Rollback puts the mark back and does not publish.
    # A committed savepoint carries both callbacks to its parent, so the
    # publish waits for the outermost commit and a rolled-back savepoint
    # never reaches it.
    def hold_referral_publication(pending, provenance_entities, tenant)
      transaction = self.class.current_transaction
      transaction.after_rollback { restore_pending_referral_publication(pending) }
      return unless status.to_s == pending

      transaction.after_commit do
        publish_committed_referral_status(pending, provenance_entities, tenant)
      end
    end

    def restore_pending_referral_publication(pending)
      @pending_referral_publication = pending
      @referral_status_rewritten_since_mark = false
    end

    # Kept only for an AASM change that is still the one about to be
    # saved: status differs from the database, equals the marked state,
    # and no rewrite has replaced that change.
    def discard_pending_referral_publication_unless_current
      return if referral_publication_still_pending?

      @pending_referral_publication = nil
    end

    def referral_publication_still_pending?
      pending = @pending_referral_publication
      return false if pending.nil? || @referral_status_rewritten_since_mark

      status.to_s == pending && status.to_s != status_in_database.to_s
    end

    # The write that first lands on the marked state is the AASM change.
    # A later write that changes status again is a rewrite. Assigning the
    # same value leaves the mark, so a rolled-back save can be saved again.
    def note_referral_status_rewrite(value)
      pending = @pending_referral_publication
      return if pending.nil?

      new_status = value.to_s
      return if status.to_s == new_status
      return if establishing_referral_publication?(new_status)

      @referral_status_rewritten_since_mark = true
    end

    def establishing_referral_publication?(new_status)
      status.to_s != @pending_referral_publication &&
        new_status == @pending_referral_publication &&
        !@referral_status_rewritten_since_mark
    end

    def drop_referral_publication_mark
      @pending_referral_publication = nil
      @referral_publication_to_register = nil
      @referral_status_rewritten_since_mark = true
    end

    def reset_referral_publication_mark
      @pending_referral_publication = nil
      @referral_publication_to_register = nil
      @referral_status_rewritten_since_mark = false
    end

    # Latest transition wins. In-flight and cancelled transitions clear a
    # mark left by an unsaved earlier event so only authorize, deny, and
    # defer are published.
    def mark_pending_referral_publication
      new_status = aasm.to_state.to_s
      @referral_status_rewritten_since_mark = false
      @pending_referral_publication = ehr_synced_status?(new_status) ? new_status : nil
      true
    end

    def publish_committed_referral_status(new_status, provenance_entities, tenant)
      if ehr_synced_status?(new_status)
        Corvid::TenantContext.with_tenant(tenant) do
          enqueue_referral_status_sync(new_status)
        end
      end
      return if provenance_entities.nil?

      AlternateResourceReverification.record!(
        self,
        activity: "UPDATE",
        entities: provenance_entities,
        tenant: tenant
      )
    end

    # Find-or-create the outbox row, then enqueue. A raised error, or a
    # falsy perform_later, is logged by class name only and swallowed:
    # the committed transition must not raise, and a pending row (if the
    # insert landed) stays for a later sweep. ActiveJob rescues
    # EnqueueError inside enqueue and returns false. perform_later still
    # yields the job; the logged class is that job's enqueue_error class
    # when the job is available, otherwise ActiveJob::EnqueueError.
    def enqueue_referral_status_sync(target_status)
      tenant = Corvid::TenantContext.current_tenant_identifier
      sync = find_or_create_status_sync(target_status, tenant)
      enqueued_job = nil
      enqueued = ReferralStatusSyncJob.perform_later(sync.id, tenant) do |job|
        enqueued_job = job
      end
      log_status_sync_enqueue_failure(enqueued_job&.enqueue_error) unless enqueued
    rescue StandardError, NotImplementedError => error
      log_status_sync_enqueue_failure(error)
    end

    def find_or_create_status_sync(target_status, tenant)
      status = target_status.to_s
      key = ReferralStatusSync.idempotency_key_for(self, status)
      ReferralStatusSync.create_or_find_by!(idempotency_key: key) do |sync|
        assign_status_sync(sync, status, tenant)
      end
    end

    def assign_status_sync(sync, status, tenant)
      sync.tenant_identifier = tenant
      sync.facility_identifier = facility_identifier
      sync.prc_referral = self
      sync.referral_identifier = referral_identifier
      sync.target_status = status
      sync.chs_approval_status = CHS_STATUS_MAP[status] || CHS_STATUS_DEFAULT
    end

    def log_status_sync_enqueue_failure(error)
      error_class = error ? error.class.name : ActiveJob::EnqueueError.name
      Rails.logger.warn(
        "PrcReferral: referral status sync enqueue failed error_class=#{error_class}"
      )
    end

    def ehr_synced_status?(status_value)
      EHR_SYNCED_STATUSES.include?(status_value.to_s)
    end

    def authorization_provenance_entities
      AlternateResourceReverification.snapshot_entities(alternate_resource_checks.reload)
    end

    def blocker_for(resource_type, check)
      return "#{resource_type}: not checked" if check.nil?
      return "#{resource_type}: not current" if unavailable_but_not_current?(check)
      return if check.exhausted_or_unavailable?

      detail = check.status.to_s.tr("_", " ")
      detail = "#{detail} (coordination of benefits not complete)" if check.enrolled?
      "#{resource_type}: #{detail}"
    end

    # Unavailable by status, but not a determination for the authorization
    # date. Resource type and a fixed reason only — no patient, payer, or
    # policy data (ADR 0003).
    def unavailable_but_not_current?(check)
      check.exhausted_or_unavailable? && !check.current_for?(Date.current, as_of: Time.current)
    end

    def reverify_before_verify_alternate_resources
      reverify_for_event(:verify_alternate_resources)
    end

    def reverify_before_complete_priority_assignment
      reverify_for_event(:complete_priority_assignment)
    end

    def reverify_before_authorize
      reverify_for_event(:authorize)
    end

    def reverify_for_event(event_name)
      refresh_stale_alternate_resources if event_can_leave_state?(event_name)
      true
    end

    def refresh_stale_alternate_resources(adapter: Corvid.adapter)
      AlternateResourceReverification.reverify_stale!(
        self, date_of_service: Date.current, as_of: Time.current, adapter: adapter
      )
    end

    # From-states only. Guards run after the refresh and must not be
    # consulted here, or a stale row would skip the payer call that
    # could make the guard pass.
    def event_can_leave_state?(event_name)
      event = self.class.aasm.state_machine.events[event_name]
      return false unless event

      event.transitions_from_state?(aasm.current_state)
    end

    # Get authorization number from RCIS (source of truth).
    # Falls back to local cache if RCIS unavailable.
    def generate_authorization_number
      cached_authorization_number
    end

    def refresh_medical_priority_cache!(priority_value)
      return if priority_value == medical_priority && !medical_priority_cache_stale?

      update_columns(
        medical_priority: priority_value,
        medical_priority_cached_at: Time.current
      )
    end

    def refresh_authorization_number_cache!(auth_number_value)
      return if auth_number_value == authorization_number && !authorization_number_cache_stale?

      update_columns(
        authorization_number: auth_number_value,
        authorization_number_cached_at: Time.current
      )
    end

    def auto_populate_checklist
      Corvid::EligibilityChecklistService.populate!(self)
      # Safe only because populate! has just passed the service guard (ambient tenant unset or equal to the referral's tenant; persisted row's tenant equal to it).
      Corvid::TenantContext.with_tenant(tenant_identifier) do
        create_exception_review_task_if_needed
      end
    rescue => e
      Rails.logger.warn("PrcReferral: Failed to auto-populate checklist: #{e.message}")
    end

    def create_exception_review_task_if_needed
      return unless requires_exception_review?

      tasks.create!(
        tenant_identifier: tenant_identifier,
        facility_identifier: facility_identifier,
        description: exception_review_task_description,
        priority: :urgent
      )
    end

    def exception_review_task_description
      case notification_status
      when "late"
        "Exception review required: late notification " \
          "(#{format_notification_delay(notification_delay_seconds)} after service start)"
      when "missing"
        "Exception review required: notification timing missing " \
          "(service start or notification date not recorded)"
      else
        "Exception review required: notification timing could not be determined " \
          "(impossible ordering, invalid value, or configuration)"
      end
    end

    # Exact: whole hours, then any minutes and seconds, with a fractional
    # second rounded up, so a delay just past the grace period is never shown
    # as the grace period itself.
    def format_notification_delay(seconds)
      total = seconds.ceil
      hours, rest = total.divmod(3600)
      minutes, secs = rest.divmod(60)
      parts = [ "#{hours} #{'hour'.pluralize(hours)}" ]
      parts << "#{minutes} #{'minute'.pluralize(minutes)}" if minutes.positive?
      parts << "#{secs} #{'second'.pluralize(secs)}" if secs.positive?
      parts.join(" ")
    end

    # Exact difference in seconds, as a Rational. Nil when either is missing.
    def notification_delay_seconds
      started = service_start
      notified = notification_date
      return nil if started.nil? || notified.nil?

      notified.to_r - started.to_r
    end

    # Fails closed: any error, an unexpected grace period, or an impossible
    # ordering is indeterminate, never timely.
    def notification_timing
      return "indeterminate" unless notification_instants_acceptable?

      started = service_start
      notified = notification_date
      return "missing" if started.nil? || notified.nil?

      now = Time.current
      return "indeterminate" if notified < started || notified > now || started > now

      grace_hours = notification_grace_period
      return "indeterminate" unless plain_finite_number?(grace_hours)

      notification_delay_seconds <= grace_hours * 3600 ? "timely" : "late"
    rescue StandardError => e
      Rails.logger.warn("PrcReferral: notification timing could not be determined: #{e.class}")
      "indeterminate"
    end

    # Integer or Float only. An ActiveSupport::Duration claims to be Numeric
    # but multiplies as seconds, so `72.hours * 3600` would make every delay
    # timely; Rational, BigDecimal and Complex are refused as well.
    def plain_finite_number?(value)
      case value
      when Integer, Float then value.finite?
      else false
      end
    end

    def notification_instants_acceptable?
      NOTIFICATION_INSTANT_ATTRIBUTES.all? do |attr|
        !notification_instant_assigned?(attr) || acceptable_notification_instant?(attr)
      end
    end

    # Changed, or assigned since the last load or save even when the cast
    # value did not change (an unparseable string casts to nil, as a missing
    # value does).
    def notification_instant_assigned?(attr)
      attribute_changed?(attr) || public_send(:"#{attr}_came_from_user?")
    end

    def notification_instants_are_timestamps
      NOTIFICATION_INSTANT_ATTRIBUTES.each do |attr|
        next unless notification_instant_assigned?(attr)
        next if acceptable_notification_instant?(attr)

        errors.add(attr, "must be a timestamp with an explicit time of day")
      end
    end

    # The whitelist for a changed raw value. Anything not listed (a Date, a
    # DateTime, a number, a symbol, a date-only or free-form string, a hash
    # without hour and minute) is refused.
    def acceptable_notification_instant?(attr)
      raw = read_attribute_before_type_cast(attr)
      case raw
      when nil then true
      when ActiveSupport::TimeWithZone then true
      when Time then true
      when String then iso_8601_date_time?(raw) && !public_send(attr).nil?
      when Hash then multiparameter_hash_with_time_of_day?(attr, raw)
      else false
      end
    end

    # A calendar date and a clock time that exist; Time parsing alone would
    # roll 30 February over to March.
    def iso_8601_date_time?(value)
      match = ISO_8601_DATE_TIME.match(value.strip)
      return false unless match

      Date.valid_date?(match[:year].to_i, match[:month].to_i, match[:day].to_i) &&
        match[:hour].to_i <= 23 && match[:minute].to_i <= 59 && match[:second].to_i <= 59
    end

    def multiparameter_hash_with_time_of_day?(attr, raw)
      recorded, acceptable = (@notification_instant_hashes || {})[attr]
      return acceptable if recorded.equal?(raw)

      multiparameter_time_with_time_of_day?(raw)
    end

    def multiparameter_time_with_time_of_day?(hash)
      hash.keys.all? { |key| MULTIPARAMETER_TIME_KEYS.cover?(key) } &&
        (1..5).all? { |key| !hash[key].nil? }
    end

    def record_management_approval
      return unless eligibility_checklist

      eligibility_checklist.verify_item!(
        :management_approved,
        by: pending_approval_by!
      )
    end

    # The reject_management! bang event runs this after-callback inside
    # AASM's requires_new transaction, so a StoreError raised here rolls
    # back the already-saved status. Storing before update! keeps the
    # store failure from writing the rejection fields.
    def record_management_rejection
      attrs = {
        management_rejected_at: Time.current,
        management_rejected_by_identifier: rejecting_by
      }
      if rejection_reason.present?
        attrs[:management_rejection_reason_token] = Corvid.vault_text_gateway.store(
          case_token: self.case&.id&.to_s || "unknown",
          kind: :reason,
          text: rejection_reason
        )
      end
      update!(attrs)

      # A returned referral is not approved — clear any approval marker.
      eligibility_checklist&.clear_management_approval!
    end

    def record_deferred_determination
      record_determination!(outcome: "deferred", decision_method: "automated")
    end
  end
end
