# frozen_string_literal: true

module Corvid
  # PRC referral state machine. Tracks the authorization workflow for a
  # ServiceRequest that lives in the EHR.
  #
  # referral_identifier is an opaque external token (per ADR 0001) — not
  # a Rails FK. Resolved via Corvid.adapter.find_referral.
  class PrcReferral < Corvid::ApplicationRecord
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
    DECISION_CLOCK_DECIDED_STATUSES = EHR_SYNCED_STATUSES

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
    # restrict, not destroy: follow-up requests are an append-only record of
    # what a treating provider asked for against this referral.
    has_many :follow_up_requests, dependent: :restrict_with_error, class_name: "Corvid::ReferralFollowUpRequest"
    # restrict, not destroy: follow-ups are an append-only record of outreach
    # on this referral. Recording one never changes the referral: no status,
    # no touch, no fulfilment report. PrcReferral has no guarded transition
    # to a scheduled state yet.
    has_many :referral_follow_ups, dependent: :restrict_with_error, class_name: "Corvid::ReferralFollowUp"
    # restrict, not destroy: the outbox is the record of what was sent.
    has_many :referral_status_syncs, dependent: :restrict_with_error,
      class_name: "Corvid::ReferralStatusSync"
    # nullify, not destroy: a claim outlives the referral that occasioned it —
    # it has its own lifecycle with the payer and its own financial record.
    has_many :claim_submissions, dependent: :nullify, class_name: "Corvid::ClaimSubmission"

    validates :referral_identifier, presence: true
    validates :referral_identifier, uniqueness: { scope: [ :tenant_identifier, :facility_identifier ] }

    # MedicalPriorityService writes this. Null until a priority is assigned.
    # Same set as corvid_prc_referrals_priority_system_check (ADR 0002).
    PRIORITY_SYSTEMS = %w[corvid_v1].freeze
    validates :priority_system, inclusion: { in: PRIORITY_SYSTEMS }, allow_nil: true
    PRIORITY_REVIEW_BLOCKER = "medical priority not reviewed"
    PRIORITY_REVIEW_STATUSES = %w[priority_assignment committee_review].freeze
    PRIORITY_REVIEW_COLUMNS = %i[
      reviewed_medical_priority
      priority_reviewed_by_identifier
      priority_reviewed_at
      priority_review_rationale_token
    ].freeze
    PRIORITY_REVIEW_SAVE_STATUSES = %w[authorized committee_review].freeze

    # Referrals for a given patient. Joins the parent Case since the
    # patient_identifier lives there (the referral is case-scoped).
    # Eager-loads the case so callers iterating referrals don't N+1.
    scope :for_patient_identifier, ->(patient_identifier) {
      includes(:case).references(:case)
        .where(corvid_cases: { patient_identifier: patient_identifier })
    }

    # Both flags are pinned. whiny_transitions: a refused event raises
    # AASM::InvalidTransition, so a referral never silently fails to advance.
    # whiny_persistence: aasm 6 flipped its default to true, which would
    # make a bang event on an invalid record raise instead of returning false.
    aasm column: :status, whiny_transitions: true, whiny_persistence: false do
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
      after_all_transitions :mark_decision_clock
      after_all_transitions :mark_priority_review_authorization

      event :submit do
        transitions from: :draft, to: :submitted
      end

      event :begin_eligibility_review do
        transitions from: :submitted, to: :eligibility_review,
                    after: :auto_populate_checklist
      end

      event :request_management_approval do
        transitions from: :eligibility_review, to: :management_approval,
                    guard: :checklist_items_except_approval_complete?
      end

      event :approve_management do
        transitions from: :management_approval, to: :alternate_resource_review,
                    guard: :approver_distinct_from_submitter?,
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
      # A recorded medical-priority review is current only for this stay in
      # assignment/committee. Clear reviewed_medical_priority on the same
      # persist as the status change so a rolled-back return keeps the review.
      event :return_to_eligibility_review do
        transitions from: [ :alternate_resource_review, :priority_assignment, :committee_review, :exception_review ],
                    to: :eligibility_review,
                    after: :invalidate_reviewed_medical_priority
      end

      # Re-verify in the event callback, not the guard. Guards are pure and
      # may_? would otherwise hit the payer on every check. AASM runs the
      # callback even when no transition leaves the current state, so each
      # callback checks from-states (ignoring guards) before any payer call.
      #
      # A bang fire refreshes in before_transaction, outside the transaction
      # AASM wraps the event in, and marks that event so before does not
      # refresh again. A refusal rolls AASM's transaction back. The
      # re-verification evidence is kept only when no enclosing caller
      # transaction is rolled back. after_transaction runs in an ensure and
      # always clears the mark, so the next fire re-verifies. A raise inside
      # before_transaction clears the mark there too: that callback sits
      # outside the ensure. A non-bang fire never sets the mark. Only before
      # runs, once, and the guard runs after that refresh.
      event :verify_alternate_resources,
            before_transaction: -> { mark_and_reverify(:verify_alternate_resources) },
            before: -> { reverify_unless_marked(:verify_alternate_resources) },
            after_transaction: -> { clear_reverification_mark(:verify_alternate_resources) } do
        transitions from: :alternate_resource_review, to: :priority_assignment,
                    guard: :alternate_resources_exhausted?
      end

      event :complete_priority_assignment,
            before_transaction: -> { mark_and_reverify(:complete_priority_assignment) },
            before: -> { reverify_unless_marked(:complete_priority_assignment) },
            after_transaction: -> { clear_reverification_mark(:complete_priority_assignment) } do
        transitions from: :priority_assignment, to: :committee_review, guard: :reviewed_requires_committee?
        transitions from: :priority_assignment, to: :authorized, guard: :reviewed_resources_exhausted?
      end

      event :authorize,
            before_transaction: -> { mark_and_reverify(:authorize) },
            before: -> { reverify_unless_marked(:authorize) },
            after_transaction: -> { clear_reverification_mark(:authorize) } do
        transitions from: [ :priority_assignment, :committee_review ], to: :authorized,
                    guard: :reviewed_resources_exhausted?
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
    # of the same transition publishes once. Decision-clock marks are
    # sticky until a status write drops them; timestamps are written
    # after the row save, and a rolled-back save restores only the marks
    # that save consumed.
    # A save that persists an AASM transition into authorized or
    # committee_review re-checks the locked review and aborts when it
    # is not current. Direct update!(status:) is not an event and skips
    # this check.
    before_save :enforce_priority_review_for_authorization_save
    before_save :capture_referral_publication
    after_save :register_referral_publication
    after_save :stamp_decision_clock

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
      blockers = AlternateResourceCheck::RESOURCE_TYPES.filter_map do |type|
        blocker_for(type, by_type[type])
      end
      blockers << PRIORITY_REVIEW_BLOCKER if priority_review_missing_for_authorization?
      blockers.sort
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

      return authorization_blockers unless alternate_resources_exhausted? && priority_review_current?
      return [] if may_authorize?

      [ "referral: #{status}" ]
    end

    # Review is current only when the database row has a complete
    # review whose priority matches both the row and this instance.
    # Unsaved changes to any review column make the review not current.
    # A current tenant that differs from this referral, or a missing
    # tenant_identifier, fails closed without reading another tenant's
    # row. With no current tenant the lookup uses this instance's
    # tenant_identifier. Transition guards pass lock: true so the
    # row stays locked until the enclosing AASM transaction commits.
    # Reads leave lock false.
    def priority_review_current?(lock: false)
      return false if unsaved_priority_review_change?

      row = prc_referral_row(lock: lock)
      return false unless row && review_fields_complete?(row)
      return false unless row.reviewed_medical_priority == row.medical_priority

      medical_priority == row.reviewed_medical_priority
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

    def reviewed_requires_committee?
      priority_review_current?(lock: true) && requires_committee?
    end

    def reviewed_resources_exhausted?
      priority_review_current?(lock: true) && alternate_resources_exhausted?
    end

    # Transient attribute for the manager who approved. Set before
    # firing approve_management, read by the after callback.
    attr_writer :pending_approval_by

    def pending_approval_by
      @pending_approval_by
    end

    # Raises ArgumentError unless the approver is a non-blank String (see
    # ApproverIdentity), so management approval is never recorded with an
    # empty approver. Returns the approver as given.
    def pending_approval_by!
      if ApproverIdentity.normalize(@pending_approval_by).nil?
        raise ArgumentError, "pending_approval_by must be set before approve_management!"
      end

      @pending_approval_by
    end

    def checklist_items_except_approval_complete?
      eligibility_checklist&.items_except_approval_complete? || false
    end

    # Dual control: the approving manager must not be the person who
    # submitted the referral.
    # - Approver nil (not set yet, e.g. rendering available transitions):
    #   offered; firing still raises via pending_approval_by! in
    #   record_management_approval.
    # - Approver set but not a non-blank String (ApproverIdentity.normalize
    #   is nil): refused, submitter or not.
    # - No submitter recorded (legacy / system-submitted referrals): no-op.
    # - Otherwise refused when the normalised approver equals the normalised
    #   submitter (Unicode whitespace and zero-width characters removed).
    def approver_distinct_from_submitter?
      return true if pending_approval_by.nil?

      approver = ApproverIdentity.normalize(pending_approval_by)
      return false if approver.nil?

      submitter = ApproverIdentity.normalize(submitted_by_identifier)
      return true if submitter.nil?

      approver != submitter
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

    def notification_within_72_hours?
      return true unless emergency_flag?
      return false unless notification_date.present?

      hours_since_notification <= notification_grace_period
    end

    def notification_status
      return "not_required" unless emergency_flag?
      return "missing" if notification_date.nil?

      hours_since_notification <= notification_grace_period ? "timely" : "late"
    end

    def hours_since_notification
      return nil unless notification_date
      ((Time.current - notification_date) / 1.hour).round
    end

    def notification_grace_period
      Corvid.adapter.get_site_params&.dig(:notification_grace_period) || 72
    end

    def requires_exception_review?
      return false unless emergency_flag?
      return true if notification_date.nil?

      hours_since_notification > notification_grace_period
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

    def approve_exception_review!(rationale:, approved_by:)
      update!(
        exception_approved: true,
        exception_rationale_token: Corvid.vault_text_gateway.store(
          case_token: self.case&.id&.to_s || "unknown",
          kind: :rationale,
          text: rationale
        ),
        exception_reviewed_at: Time.current,
        exception_reviewed_by_identifier: approved_by
      )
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
      drop_decision_clock_marks_for(value)
      discard_priority_review_authorization_unless_current
    end

    def write_attribute(attr_name, value)
      note_referral_status_rewrite(value) if attr_name.to_s == "status"
      super
      return unless attr_name.to_s == "status"

      discard_pending_referral_publication_unless_current
      drop_decision_clock_marks_for(value)
      discard_priority_review_authorization_unless_current
    end

    # update_column calls update_columns. Both skip status= and
    # write_attribute, so a status write here drops the mark itself.
    # Otherwise a later update!(status:) would publish the stale event.
    def update_columns(attributes)
      wrote_status = attributes.key?(:status) || attributes.key?("status")
      result = super
      drop_referral_publication_mark if wrote_status
      @priority_review_authorization_status = nil if wrote_status
      result
    end

    def reload(...)
      super.tap do
        reset_referral_publication_mark
        clear_decision_clock_marks
        @priority_review_authorization_status = nil
      end
    end

    # dup copies instance variables, including a mark left by an unsaved
    # event. The copy is a new row and must not publish that event.
    # Submit and decision times stay with the original row.
    def initialize_dup(other)
      super
      reset_referral_publication_mark
      clear_decision_clock_marks
      @priority_review_authorization_status = nil
      self.submitted_at = nil
      self.decided_at = nil
      clear_priority_review_columns
    end

    def restore_attributes(...)
      super
      discard_pending_referral_publication_unless_current
      drop_decision_clock_marks_for(status)
      discard_priority_review_authorization_unless_current
    end

    private

    # Transition after-callback: AASM persist has not run yet, so this
    # assignment is written with the status change. Reviewer, time, and
    # rationale token stay as the history of the invalidated review.
    def invalidate_reviewed_medical_priority
      self.reviewed_medical_priority = nil
      true
    end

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
      clear_decision_clock_marks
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

    def mark_decision_clock
      new_status = aasm.to_state.to_s
      @submit_mark = true if new_status == "submitted"
      @decide_mark = new_status if decision_clock_decided_status?(new_status)
      true
    end

    def mark_priority_review_authorization
      new_status = aasm.to_state.to_s
      @priority_review_authorization_status =
        PRIORITY_REVIEW_SAVE_STATUSES.include?(new_status) ? new_status : nil
      true
    end

    def drop_decision_clock_marks_for(value)
      written = value.to_s
      @submit_mark = false if written == "draft"
      @decide_mark = false unless written == @decide_mark
    end

    def clear_decision_clock_marks
      @submit_mark = false
      @decide_mark = false
    end

    def stamp_decision_clock
      submit = @submit_mark
      decide = @decide_mark
      stamp_decision_clock_columns if saved_change_to_status?
      clear_decision_clock_marks
      hold_decision_clock_rollback(submit, decide)
    end

    def stamp_decision_clock_columns
      now = Time.current
      stamped = stamp_submitted_at_if_marked(now)
      stamped = stamp_decided_at_if_marked(now) || stamped
      assign_stored_decision_clock_timestamps if stamped
    end

    def stamp_submitted_at_if_marked(now)
      return false unless @submit_mark && status.to_s != "draft"

      stamp_nil_decision_clock_column(:submitted_at, now)
      true
    end

    def stamp_decided_at_if_marked(now)
      return false unless @decide_mark && decision_clock_decided_status?(status)

      stamp_nil_decision_clock_column(:decided_at, now)
      true
    end

    def stamp_nil_decision_clock_column(column, now)
      self.class.unscoped.where(id: id, column => nil).update_all(column => now)
    end

    def assign_stored_decision_clock_timestamps
      stored = stored_decision_clock_timestamps
      self.submitted_at, self.decided_at = stored
      clear_attribute_changes(%w[submitted_at decided_at])
    end

    def stored_decision_clock_timestamps
      return [ nil, nil ] if new_record? || id.nil?

      self.class.unscoped.where(id: id).pick(:submitted_at, :decided_at) || [ nil, nil ]
    end

    def hold_decision_clock_rollback(submit, decide)
      return unless submit || decide

      self.class.current_transaction.after_rollback do
        restore_decision_clock_after_rollback(submit, decide)
      end
    end

    def restore_decision_clock_after_rollback(submit, decide)
      assign_stored_decision_clock_timestamps
      @submit_mark = true if submit && status.to_s != "draft"
      @decide_mark = decide if decide && status.to_s == decide
    end

    def decision_clock_decided_status?(status_value)
      DECISION_CLOCK_DECIDED_STATUSES.include?(status_value.to_s)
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

    # Bang fires only. Marks the event, then refreshes once. before skips
    # when the mark is set. A non-bang fire never calls this, and the bang
    # check refuses to mark if it does. A raise here drops the mark:
    # before_transaction is outside the ensure that runs after_transaction.
    # finished stays nil on that early return, so the ensure does not
    # treat "never marked" as "marked, then failed".
    def mark_and_reverify(event_name)
      return reverify_for_event(event_name) unless bang_firing?

      finished = false
      mark_reverification_fire(event_name)
      reverify_for_event(event_name)
      finished = true
      true
    ensure
      unmark_reverification_fire(event_name) if finished == false
    end

    # The before callback. Skips when this fire's bang refresh already
    # ran. Does not mark, so a non-bang fire cannot leak a skip into the
    # next one: after_transaction does not run for it.
    def reverify_unless_marked(event_name)
      return true if reverification_fire_marked?(event_name)

      reverify_for_event(event_name)
    end

    # AASM calls this from the ensure around a bang fire, success or not.
    def clear_reverification_mark(event_name)
      unmark_reverification_fire(event_name)
      true
    end

    def bang_firing?
      aasm.current_event.to_s.end_with?("!")
    end

    def mark_reverification_fire(event_name)
      (@reverification_fires ||= {})[event_name] = true
    end

    def reverification_fire_marked?(event_name)
      @reverification_fires&.[](event_name) == true
    end

    def unmark_reverification_fire(event_name)
      @reverification_fires&.delete(event_name)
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
        description: "Exception review required: late notification (#{hours_since_notification || 'missing'} hours)",
        priority: :urgent
      )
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

    def priority_review_missing_for_authorization?
      return false unless PRIORITY_REVIEW_STATUSES.include?(status.to_s)

      !priority_review_current?
    end

    def unsaved_priority_review_change?
      PRIORITY_REVIEW_COLUMNS.any? { |column| attribute_changed?(column) }
    end

    def enforce_priority_review_for_authorization_save
      return unless persisting_priority_review_authorization?

      throw :abort unless priority_review_current?(lock: true)
    end

    def persisting_priority_review_authorization?
      marked = @priority_review_authorization_status
      return false if marked.nil?

      status.to_s == marked && status.to_s != status_in_database.to_s
    end

    def discard_priority_review_authorization_unless_current
      return if persisting_priority_review_authorization?

      @priority_review_authorization_status = nil
    end

    # Return nil when a current tenant is set and differs from this
    # referral, or when this referral has no tenant_identifier.
    # Otherwise read the row by id and this instance's tenant. With
    # no tenant context, bypass the default scope that would raise
    # and still filter by that tenant.
    def prc_referral_row(lock:)
      return if new_record? || id.nil?
      return if tenant_identifier.blank?

      current_tenant = Corvid::TenantContext.current_tenant_identifier
      return if current_tenant && current_tenant != tenant_identifier

      relation =
        if current_tenant
          self.class.where(id: id, tenant_identifier: tenant_identifier)
        else
          self.class.unscoped.where(id: id, tenant_identifier: tenant_identifier)
        end
      relation = relation.lock if lock
      relation.first
    end

    def review_fields_complete?(row)
      ApproverIdentity.normalize(row.priority_reviewed_by_identifier).present? &&
        row.priority_reviewed_at.present? &&
        row.priority_review_rationale_token.present? &&
        row.reviewed_medical_priority.present?
    end

    def clear_priority_review_columns
      self.automatic_medical_priority = nil
      self.reviewed_medical_priority = nil
      self.priority_reviewed_by_identifier = nil
      self.priority_reviewed_at = nil
      self.priority_review_rationale_token = nil
    end
  end
end
