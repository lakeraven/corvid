# frozen_string_literal: true

module Corvid
  # Emits channel-agnostic patient notification records for PRC referral
  # status changes and documentation requests (corvid#916, slice 1 of #154).
  # Delivery, channels, and preferences are later slices.
  #
  # Every call returns a Result whose outcome is one of:
  # - :emitted             a new record was created
  # - :already_emitted     the record for this key already exists (returned)
  # - :not_applicable      determined: this status does not notify
  # - :could_not_determine missing, unknown, stale, or cross-tenant data
  #
  # Fail closed: a missing referral, an unknown or blank status, a status
  # that disagrees with the database, a tenant mismatch, a denial with no
  # recorded denied determination, or bad documentation input never emits.
  #
  # The status check, the denial-token read, and the insert run as one unit
  # in a (nested) transaction holding a FOR SHARE lock on the referral row,
  # read by id and explicit tenant. A concurrent status change either
  # commits first, and the check sees it, or waits until the insert commits.
  #
  # Notification text is fixed template text. No referral or patient data
  # is interpolated, and a denial explanation is only the vault token of
  # the latest denied determination, never copied or invented text.
  class ReferralNotificationService
    Result = Data.define(:outcome, :notification)

    KNOWN_STATUSES = Corvid::PrcReferral.aasm.states.map { |state| state.name.to_s }.freeze

    STATUS_KINDS = {
      "submitted" => "referral_submitted",
      "authorized" => "referral_approved",
      "denied" => "referral_denied"
    }.freeze

    DOCUMENTATION_STATUSES = %w[
      submitted eligibility_review management_approval alternate_resource_review
      priority_assignment committee_review exception_review
    ].freeze

    SUBMITTED_NEXT_STEPS = "Your referral has been received by your Purchased/Referred Care " \
      "office and is being reviewed. You do not need to do anything right now. " \
      "We will let you know when a decision is made or if we need more information."

    APPROVED_NEXT_STEPS = "Your referral has been approved. Before your appointment, contact " \
      "your Purchased/Referred Care office to confirm the provider, the date, and what is " \
      "covered. Bring your insurance cards to the appointment."

    DENIED_NEXT_STEPS = "Your referral was not approved. Contact your Purchased/Referred Care " \
      "office if you have questions about this decision."

    DENIED_APPEAL_INFO = "You can ask for this decision to be reviewed. Contact your " \
      "Purchased/Referred Care office for how to appeal and the time limit that applies."

    DOCUMENTATION_NEXT_STEPS = "Your Purchased/Referred Care office needs more documents " \
      "to continue reviewing your referral. Contact the office or bring the requested " \
      "documents as soon as you can. Your referral may be delayed until they are received."

    def notify_status_change(referral)
      with_locked_status(referral) do |status|
        kind = STATUS_KINDS[status]
        next not_applicable unless kind

        attributes = { next_steps: next_steps_for(kind) }
        if kind == "referral_denied"
          token = latest_denial_token(referral)
          next could_not_determine if token.blank?

          attributes[:explanation_token] = token
          attributes[:appeal_info] = DENIED_APPEAL_INFO
        end

        emit(referral, kind, status, status_change_key(referral, kind), attributes)
      end
    end

    def notify_documentation_needed(referral, request_identifier:, document_types:)
      return could_not_determine unless valid_request_identifier?(request_identifier)
      return could_not_determine unless valid_document_types?(document_types)

      with_locked_status(referral) do |status|
        next not_applicable unless DOCUMENTATION_STATUSES.include?(status)

        emit(
          referral, "documentation_needed", status,
          documentation_key(referral, request_identifier),
          next_steps: DOCUMENTATION_NEXT_STEPS,
          documentation_request_identifier: request_identifier,
          document_types: document_types.dup
        )
      end
    end

    private

    # Yields the status both the in-memory referral and the database agree
    # on, holding a lock on the referral row until the block's work (the
    # denial-token read and the insert) is done, and returns the block's
    # Result. Returns could_not_determine when the status cannot be trusted.
    #
    # FOR SHARE is enough: it blocks a concurrent status UPDATE (which needs
    # FOR UPDATE / FOR NO KEY UPDATE) until this transaction ends, waits for
    # a writer already holding the row, and still lets concurrent notifiers
    # for the same referral proceed. Blocks must use `next`, not `return`.
    def with_locked_status(referral)
      tenant = trusted_tenant(referral)
      return could_not_determine unless tenant

      status = referral.status
      return could_not_determine unless status.is_a?(String) && KNOWN_STATUSES.include?(status)

      Corvid::PrcReferral.transaction(requires_new: true) do
        persisted = Corvid::PrcReferral.uncached do
          Corvid::PrcReferral.unscoped
            .where(id: referral.id, tenant_identifier: tenant)
            .lock("FOR SHARE")
            .pick(:status)
        end
        next could_not_determine unless persisted == status

        yield status
      end
    end

    # The current tenant, when it is set and owns this persisted referral.
    def trusted_tenant(referral)
      return nil unless referral.is_a?(Corvid::PrcReferral) && referral.persisted?

      tenant = Corvid::TenantContext.current_tenant_identifier
      return nil if tenant.blank? || referral.tenant_identifier.blank?
      return nil unless tenant == referral.tenant_identifier

      tenant
    end

    def latest_denial_token(referral)
      Corvid::Determination.unscoped
        .where(
          tenant_identifier: referral.tenant_identifier,
          determinable_type: Corvid::PrcReferral.polymorphic_name,
          determinable_id: referral.id,
          outcome: "denied"
        )
        .order(determined_at: :desc, id: :desc)
        .pick(:reasons_token)
    end

    def valid_request_identifier?(request_identifier)
      # Surrounding whitespace would yield a different idempotency key from
      # the trimmed identifier, so it is refused rather than normalised.
      request_identifier.is_a?(String) && request_identifier.present? &&
        request_identifier == request_identifier.strip
    end

    def valid_document_types?(document_types)
      document_types.is_a?(Array) && document_types.any? &&
        document_types.all? { |code| code.is_a?(String) && PatientNotification::DOCUMENT_TYPES.include?(code) }
    end

    def next_steps_for(kind)
      case kind
      when "referral_submitted" then SUBMITTED_NEXT_STEPS
      when "referral_approved" then APPROVED_NEXT_STEPS
      when "referral_denied" then DENIED_NEXT_STEPS
      end
    end

    def status_change_key(referral, kind)
      "prc_referral:#{referral.id}:patient_notification:#{kind}"
    end

    def documentation_key(referral, request_identifier)
      "prc_referral:#{referral.id}:patient_notification:documentation_needed:#{request_identifier}"
    end

    # create_or_find_by! inserts inside its own savepoint, so a unique-index
    # race (RecordNotUnique) rolls back only that savepoint and never aborts
    # an enclosing transaction.
    def emit(referral, kind, status, key, attributes)
      notification = PatientNotification.create_or_find_by!(idempotency_key: key) do |record|
        record.tenant_identifier = referral.tenant_identifier
        record.facility_identifier = referral.facility_identifier
        record.prc_referral = referral
        record.kind = kind
        record.referral_status = status
        record.assign_attributes(attributes)
      end

      Result.new(
        outcome: notification.previously_new_record? ? :emitted : :already_emitted,
        notification: notification
      )
    end

    def could_not_determine
      Result.new(outcome: :could_not_determine, notification: nil)
    end

    def not_applicable
      Result.new(outcome: :not_applicable, notification: nil)
    end
  end
end
