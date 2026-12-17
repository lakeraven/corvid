# frozen_string_literal: true

module Corvid
  # A referral handed to a community organisation, and the only place its
  # status may change. Codes only: no free-text column.
  #
  # Created only through initiate!, which writes the opening history row in
  # the same savepoint. Status starts at "initiated" and moves only through
  # transition!. Assignment, update, update_attribute, and
  # save(validate: false) cannot change status. tenant_identifier,
  # referral_identifier, patient_identifier, and
  # receiving_organization_identifier are immutable after create.
  # facility_identifier may change.
  #
  # destroy is refused. delete, delete_all, and raw SQL bypass callbacks and
  # are not guarded by the model. The foreign key still blocks deleting a
  # referral that has history.
  #
  # The history row is written before the status changes. If that row is
  # invalid the status is left as it was and the savepoint rolls back.
  # transition! requires the current tenant to be this row's tenant, re-reads
  # the locked row with that tenant in the query, and refuses when the record
  # has unsaved changes instead of discarding them.
  #
  # delivery_recorded? and status_confirmed? fail closed. Confirmation needs a
  # contiguous history: sequence 1 is from nothing to initiated, each later
  # row continues the previous one along an allowed edge, and the status
  # column matches the latest row. delivery_recorded? also requires status
  # delivered or outcome_recorded, and a delivered row in that history.
  #
  # open_loops reads the tenant it is given, oldest first. A referral leaves
  # that list only when its status is terminal and the latest history row for
  # the same tenant has that same to_status. An unconfirmed row stays listed.
  # Inside a different tenant context it returns none and does not query the
  # other tenant. A blank or non-string tenant raises ArgumentError.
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
    IMMUTABLE_IDENTIFIERS = %w[
      tenant_identifier referral_identifier patient_identifier receiving_organization_identifier
    ].freeze

    class TransitionNotAllowed < StandardError; end

    # restrict, not destroy: the history is the evidence of what happened.
    # destroy is refused either way. delete and delete_all skip this.
    has_many :transitions, -> { order(sequence: :asc) },
             class_name: "Corvid::CommunityReferralTransition",
             foreign_key: :community_referral_id,
             inverse_of: :community_referral,
             dependent: :restrict_with_error

    validates :referral_identifier, :patient_identifier, :receiving_organization_identifier, presence: true
    validates :referral_identifier, uniqueness: { scope: :tenant_identifier }
    validates :status, inclusion: { in: STATUSES }
    validate :status_starts_initiated, on: :create
    validate :created_only_through_initiate, on: :create
    validate :status_changes_only_through_transition, on: :update
    validate :immutable_identifiers_unchanged, on: :update

    before_create :abort_unless_initiating
    before_update :abort_disallowed_update
    before_destroy { throw(:abort) }

    class << self
      # Creates the referral and sequence 1 (from nothing to initiated) in
      # one savepoint. Raises before any write when no tenant is set.
      # Takes keywords, or one Hash of the same keys.
      def initiate!(attributes = nil, **keywords)
        keywords = attributes.to_h.symbolize_keys.merge(keywords) unless attributes.nil?
        initiate_with!(**keywords)
      end

      # Unknown or missing keys raise ArgumentError, as keywords do.
      def initiate_with!(referral_identifier:, patient_identifier:, receiving_organization_identifier:,
                         actor_identifier:, facility_identifier: nil, occurred_at: Time.current)
        require_current_tenant!
        transaction(requires_new: true) do
          referral = create!(
            referral_identifier: referral_identifier,
            patient_identifier: patient_identifier,
            receiving_organization_identifier: receiving_organization_identifier,
            facility_identifier: facility_identifier,
            status: "initiated"
          ) { |record| record.send(:permit_initiate!) }
          referral.send(:record_initial_transition!, actor_identifier:, occurred_at:)
          referral
        end
      end

      # Referrals for this tenant that are not a confirmed terminal, oldest
      # first. A row drops out only when status is terminal and the latest
      # history row for the same tenant has that to_status. Anything
      # unconfirmed stays listed. A blank or non-string argument is refused.
      # A context set to some other tenant yields none: this does not list
      # that other tenant's rows.
      def open_loops(tenant_identifier:)
        raise ArgumentError, "tenant_identifier is required" if blank_tenant_argument?(tenant_identifier)
        return none if foreign_tenant_context?(tenant_identifier)

        unscoped
          .where(tenant_identifier: tenant_identifier)
          .where(open_loop_sql, tenant_identifier, tenant_identifier)
          .order(created_at: :asc, id: :asc)
      end

      private

      def require_current_tenant!
        return unless TenantContext.current_tenant_identifier.nil?

        raise MissingTenantContextError, "current_tenant_identifier not set"
      end

      def blank_tenant_argument?(tenant_identifier)
        return true unless tenant_identifier.is_a?(::String)

        tenant_identifier.strip.empty?
      end

      def foreign_tenant_context?(tenant_identifier)
        current = TenantContext.current_tenant_identifier
        !current.nil? && current != tenant_identifier
      end

      # Leave the list only for a terminal status that the latest history
      # row, in this tenant, repeats. Both sides of the comparison filter
      # on tenant_identifier.
      def open_loop_sql
        quoted = TERMINAL_STATUSES.map { |status| connection.quote(status) }.join(", ")
        <<~SQL.squish
          NOT (
            corvid_community_referrals.status IN (#{quoted})
            AND EXISTS (
              SELECT 1
              FROM corvid_community_referral_transitions AS latest
              WHERE latest.community_referral_id = corvid_community_referrals.id
                AND latest.tenant_identifier = corvid_community_referrals.tenant_identifier
                AND latest.tenant_identifier = ?
                AND latest.to_status = corvid_community_referrals.status
                AND latest.sequence = (
                  SELECT MAX(prior.sequence)
                  FROM corvid_community_referral_transitions AS prior
                  WHERE prior.community_referral_id = corvid_community_referrals.id
                    AND prior.tenant_identifier = corvid_community_referrals.tenant_identifier
                    AND prior.tenant_identifier = ?
                )
            )
          )
        SQL
      end
    end

    # Locks the row, re-reads status, and appends one allowed transition.
    # The history row is validated and inserted before status changes. A
    # refusal leaves status as the database has it, never as the refused
    # target. Unsaved changes are refused and left in memory.
    def transition!(to_status, actor_identifier:, occurred_at: Time.current, reason_code: nil)
      require_transition_context!
      refuse_unsaved_changes!
      transaction(requires_new: true) do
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

    # True only when status is delivered or outcome_recorded, a delivered
    # row is in a consistent history, and the status column agrees with the
    # latest row. A bad chain is not a delivery.
    def delivery_recorded?
      return false unless status == "delivered" || status == "outcome_recorded"

      status_confirmed? && history.exists?(to_status: "delivered")
    end

    # Persisted, with a contiguous allowed chain whose latest to_status is
    # the status column. A gap, a bad opening, or a disagreement is not
    # confirmed.
    def status_confirmed?
      return false unless persisted?
      return false unless consistent_history_chain?

      latest_history_status == status
    end

    private

    def permit_initiate!
      @creating_via_initiate = true
    end

    def initiating?
      @creating_via_initiate == true
    end

    # Opening history row: sequence 1, from nothing to initiated.
    def record_initial_transition!(actor_identifier:, occurred_at:)
      writing_history do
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
    end

    def writing_history(&block)
      CommunityReferralTransition.send(:with_referral_authority, self, &block)
    end

    def require_transition_context!
      current = TenantContext.current_tenant_identifier
      if current.nil?
        raise MissingTenantContextError, "current_tenant_identifier not set"
      end
      return if current == tenant_identifier && current == tenant_identifier_in_database

      raise ActiveRecord::RecordNotFound
    end

    def refuse_unsaved_changes!
      return unless has_changes_to_save?

      raise TransitionNotAllowed, "transition is not allowed"
    end

    def lock_for_transition!
      locked = self.class.unscoped.where(id: id, tenant_identifier: tenant_identifier).lock.first!
      @attributes.write_from_database("status", locked.status)
      @mutations_from_database = nil
    end

    def ensure_transition_allowed!(to_status)
      return if to_status.is_a?(::String) && ALLOWED_TRANSITIONS.fetch(status, []).include?(to_status)

      raise TransitionNotAllowed, "transition is not allowed"
    end

    def append_transition!(to_status, actor_identifier:, occurred_at:, reason_code:)
      writing_history do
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

    def latest_history_status
      history.reorder(sequence: :desc).pick(:to_status)
    end

    def consistent_history_chain?
      rows = history.pluck(:sequence, :from_status, :to_status).sort_by(&:first)
      return false if rows.empty?
      return false unless rows.map(&:first) == (1..rows.size).to_a

      rows.each_with_index.all? { |row, index| history_step_allowed?(rows, row, index) }
    end

    def history_step_allowed?(rows, row, index)
      _sequence, from_status, to_status = row
      if index.zero?
        from_status.nil? && to_status == "initiated"
      else
        from_status == rows[index - 1][2] && ALLOWED_TRANSITIONS.fetch(from_status, []).include?(to_status)
      end
    end

    def status_starts_initiated
      return if status == "initiated"

      errors.add(:status, "must be initiated")
    end

    def created_only_through_initiate
      return if initiating?

      errors.add(:base, "can only be created through initiate!")
    end

    def abort_unless_initiating
      throw(:abort) unless initiating?
    end

    def status_changes_only_through_transition
      return unless will_save_change_to_status?
      return if @status_change_via_transition

      errors.add(:status, "can only change through transition!")
    end

    def immutable_identifiers_unchanged
      IMMUTABLE_IDENTIFIERS.each do |name|
        next unless will_save_change_to_attribute?(name)

        errors.add(name.to_sym, "cannot be changed")
      end
    end

    def abort_disallowed_update
      return unless status_change_outside_transition? || immutable_identifier_changed?

      throw(:abort)
    end

    def status_change_outside_transition?
      will_save_change_to_status? && !@status_change_via_transition
    end

    def immutable_identifier_changed?
      IMMUTABLE_IDENTIFIERS.any? { |name| will_save_change_to_attribute?(name) }
    end
  end
end
