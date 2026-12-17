# frozen_string_literal: true

module Corvid
  # A referral handed to a community organisation, and the only place its
  # status may change. Codes only: no free-text column.
  #
  # Status starts at "initiated" and moves only through transition!. An
  # assignment or update that touches status is refused, and the row cannot
  # be destroyed. The history row is written first; if that row is invalid
  # the status is left as it was and the transaction rolls back.
  #
  # delivery_recorded? and status_confirmed? fail closed. A missing history
  # row, or a status column that disagrees with the latest history row, is
  # not a confirmation and not a delivery.
  #
  # open_loops reads the tenant it is given. Inside a different tenant
  # context it returns none and does not query the other tenant.
  class CommunityReferral < ::ActiveRecord::Base
    self.table_name = "corvid_community_referrals"

    include TenantScoped

    # Same sets as the corvid_community_referrals_* and
    # corvid_community_referral_tx_* check constraints.
    STATUSES = %w[
      initiated accepted scheduled delivered outcome_recorded declined unable_to_reach
    ].freeze
    TERMINAL_STATUSES = %w[outcome_recorded declined unable_to_reach].freeze
    ALLOWED_TRANSITIONS = {
      "initiated" => %w[accepted declined unable_to_reach].freeze,
      "accepted" => %w[scheduled declined unable_to_reach].freeze,
      "scheduled" => %w[delivered declined unable_to_reach].freeze,
      "delivered" => %w[outcome_recorded].freeze,
      "outcome_recorded" => [].freeze,
      "declined" => [].freeze,
      "unable_to_reach" => [].freeze
    }.freeze
    DECLINE_REASONS = %w[
      client_declined capacity_full service_not_offered out_of_service_area other
    ].freeze
    UNREACHABLE_REASONS = %w[
      no_contact_after_attempts invalid_contact_information client_relocated other
    ].freeze

    class TransitionNotAllowed < StandardError; end

    # restrict, not destroy: the history is the evidence of what happened.
    has_many :transitions, -> { order(sequence: :asc) },
             class_name: "Corvid::CommunityReferralTransition",
             foreign_key: :community_referral_id,
             inverse_of: :community_referral,
             dependent: :restrict_with_error

    validates :referral_identifier, :patient_identifier, :receiving_organization_identifier, presence: true
    validates :referral_identifier, uniqueness: { scope: :tenant_identifier }
    validates :status, inclusion: { in: STATUSES }
    validate :status_starts_initiated, on: :create
    validate :status_changes_only_through_transition, on: :update

    before_destroy { throw(:abort) }

    class << self
      # Creates the referral and sequence 1 (from nothing to initiated) in
      # one transaction. Raises before any write when no tenant is set.
      # Takes keywords, or one Hash of the same keys.
      def initiate!(attributes = nil, **keywords)
        keywords = attributes.to_h.symbolize_keys.merge(keywords) unless attributes.nil?
        initiate_with!(**keywords)
      end

      # Unknown or missing keys raise ArgumentError, as keywords do.
      def initiate_with!(referral_identifier:, patient_identifier:, receiving_organization_identifier:,
                         actor_identifier:, facility_identifier: nil, occurred_at: Time.current)
        require_current_tenant!
        transaction do
          referral = create!(
            referral_identifier: referral_identifier,
            patient_identifier: patient_identifier,
            receiving_organization_identifier: receiving_organization_identifier,
            facility_identifier: facility_identifier,
            status: "initiated"
          )
          referral.send(:record_initial_transition!, actor_identifier:, occurred_at:)
          referral
        end
      end

      # Non-terminal referrals for this tenant, oldest first. A blank
      # argument is refused. A context set to some other tenant yields
      # none: this does not list that other tenant's rows.
      def open_loops(tenant_identifier:)
        raise ArgumentError, "tenant_identifier is required" if blank_tenant_argument?(tenant_identifier)
        return none if foreign_tenant_context?(tenant_identifier)

        unscoped
          .where(tenant_identifier: tenant_identifier)
          .where.not(status: TERMINAL_STATUSES)
          .order(created_at: :asc, id: :asc)
      end

      private

      def require_current_tenant!
        return unless TenantContext.current_tenant_identifier.nil?

        raise MissingTenantContextError, "current_tenant_identifier not set"
      end

      def blank_tenant_argument?(tenant_identifier)
        tenant_identifier.nil? || tenant_identifier.strip.empty?
      end

      def foreign_tenant_context?(tenant_identifier)
        current = TenantContext.current_tenant_identifier
        !current.nil? && current != tenant_identifier
      end
    end

    # Locks the row, re-reads status, and appends one allowed transition.
    # The history row is validated and inserted before status changes. A
    # refusal leaves status as the database has it, never as the refused
    # target.
    def transition!(to_status, actor_identifier:, occurred_at: Time.current, reason_code: nil)
      transaction do
        lock_for_transition!
        ensure_transition_allowed!(to_status)
        append_transition!(to_status, actor_identifier:, occurred_at:, reason_code:)
        apply_status!(to_status)
      end
      self
    end

    # History for this referral in this tenant, ordered by sequence.
    # Unscoped, with the tenant written in the query, so a missing default
    # scope cannot widen the read.
    def history
      CommunityReferralTransition.unscoped
        .where(tenant_identifier: tenant_identifier, community_referral_id: id)
        .order(:sequence)
    end

    # True only when a delivered row is in the history and the status
    # column agrees with the latest row. Disagreement is not a delivery.
    def delivery_recorded?
      status_confirmed? && history.exists?(to_status: "delivered")
    end

    # Persisted, with a latest history row whose to_status is the status
    # column. No row, or a different code, is not confirmed.
    def status_confirmed?
      return false unless persisted?

      latest = history.reorder(sequence: :desc).pick(:to_status)
      !latest.nil? && latest == status
    end

    private

    # Opening history row: sequence 1, from nothing to initiated.
    def record_initial_transition!(actor_identifier:, occurred_at:)
      transitions.create!(
        tenant_identifier: tenant_identifier,
        sequence: 1,
        from_status: nil,
        to_status: "initiated",
        actor_identifier: actor_identifier,
        occurred_at: occurred_at,
        reason_code: nil
      )
    end

    def lock_for_transition!
      restore_attributes if has_changes_to_save?
      lock!
    end

    def ensure_transition_allowed!(to_status)
      return if to_status.is_a?(::String) && ALLOWED_TRANSITIONS.fetch(status, []).include?(to_status)

      raise TransitionNotAllowed, "transition is not allowed"
    end

    def append_transition!(to_status, actor_identifier:, occurred_at:, reason_code:)
      transitions.create!(
        tenant_identifier: tenant_identifier,
        sequence: next_sequence,
        from_status: status,
        to_status: to_status,
        actor_identifier: actor_identifier,
        occurred_at: occurred_at,
        reason_code: reason_code
      )
    end

    # Max sequence for this referral in this tenant, plus one. The referral
    # row is already locked, so two transitions cannot take the same number.
    def next_sequence
      CommunityReferralTransition.unscoped
        .where(tenant_identifier: tenant_identifier, community_referral_id: id)
        .maximum(:sequence).to_i + 1
    end

    def apply_status!(to_status)
      previous = status
      @status_change_via_transition = true
      update!(status: to_status)
    rescue StandardError
      self.status = previous
      raise
    ensure
      @status_change_via_transition = false
    end

    def status_starts_initiated
      return if status == "initiated"

      errors.add(:status, "must be initiated")
    end

    def status_changes_only_through_transition
      return unless will_save_change_to_status?
      return if @status_change_via_transition

      errors.add(:status, "can only change through transition!")
    end
  end
end
