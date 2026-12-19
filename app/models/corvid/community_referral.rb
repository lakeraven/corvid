# frozen_string_literal: true

module Corvid
  # A referral handed to a community organisation, and the only place its
  # status may change. Codes only: no free-text column.
  #
  # Created only through initiate!, which writes the opening history row in
  # the same savepoint. Status starts at "initiated" and moves only through
  # transition!. Assignment, update, update_attribute, and
  # save(validate: false) cannot change status. tenant_identifier,
  # referral_identifier, patient_identifier,
  # receiving_organization_identifier, and created_at are immutable after
  # create. facility_identifier may change. The create permit is cleared when
  # the insert finishes, and dup and clone do not carry it.
  #
  # destroy is refused. delete, delete_all, and raw SQL bypass callbacks and
  # are not guarded by the model. The foreign key still blocks deleting a
  # referral that has history.
  #
  # The history row is written before the status changes. If that row is
  # invalid the status is left as it was and the savepoint rolls back.
  # transition! requires the current tenant to be this row's tenant, re-reads
  # the locked row with that tenant in the query, and refuses when the record
  # has unsaved changes instead of discarding them. After an outer transaction
  # rolls back a successful transition!, the in-memory object is stale until
  # reload.
  #
  # history, status_confirmed?, and delivery_recorded? use that same tenant
  # rule. They raise MissingTenantContextError when no tenant is set, and
  # ActiveRecord::RecordNotFound when the context is a different tenant.
  # Their queries still filter on tenant_identifier.
  #
  # delivery_recorded? and status_confirmed? fail closed. Confirmation needs a
  # contiguous history: sequence 1 is from nothing to initiated, each later
  # row continues the previous one along an allowed edge, each reason_code
  # matches that row's destination, occurred_at never decreases, and the
  # status column matches the latest row. delivery_recorded? also requires
  # status delivered or outcome_recorded, and a delivered row in that history.
  #
  # open_loops takes an explicit tenant argument. It works with no tenant
  # context set, and under a different context it returns none without
  # querying that other tenant. It lists the named tenant's referrals oldest
  # first. A referral leaves the list only when its status is terminal, the
  # latest history row for the same tenant has that to_status and a reason
  # that matches the destination, the history row count equals that latest
  # sequence, sequence 1 is from nothing to initiated, and every later row
  # continues the row before it: its from_status equals that row's to_status
  # and its occurred_at is not earlier. A null occurred_at or from_status,
  # or a non-finite occurred_at ('infinity' or '-infinity') on any row of
  # the chain, leaves the referral listed. A blank or non-string tenant raises
  # ArgumentError.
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
      tenant_identifier referral_identifier patient_identifier
      receiving_organization_identifier created_at
    ].freeze
    attr_readonly :tenant_identifier, :referral_identifier, :patient_identifier,
      :receiving_organization_identifier, :created_at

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
    after_create :clear_initiate_permit
    before_update :abort_disallowed_update
    before_destroy { throw(:abort) }

    class << self
      # Creates the referral and sequence 1 (from nothing to initiated) in
      # one savepoint. Raises before any write when no tenant is set.
      # Takes keywords, or one Hash of the same keys. Any other positional
      # argument raises ArgumentError.
      def initiate!(attributes = nil, **keywords)
        keywords = positional_attributes!(attributes).merge(keywords) unless attributes.nil?
        initiate_with!(**keywords)
      end

      # Unknown or missing keys raise ArgumentError, as keywords do.
      def initiate_with!(referral_identifier:, patient_identifier:, receiving_organization_identifier:,
                         actor_identifier:, facility_identifier: nil, occurred_at: Time.current)
        require_current_tenant!
        referral = nil
        transaction(requires_new: true) do
          referral = create!(
            referral_identifier: referral_identifier,
            patient_identifier: patient_identifier,
            receiving_organization_identifier: receiving_organization_identifier,
            facility_identifier: facility_identifier,
            status: "initiated"
          ) do |record|
            referral = record
            record.send(:permit_initiate!)
          end
          referral.send(:record_initial_transition!, actor_identifier:, occurred_at:)
          referral
        end
      ensure
        referral&.send(:clear_initiate_permit)
      end

      # Referrals for the named tenant that are not a confirmed terminal,
      # oldest first. The tenant is an explicit argument: this works when no
      # tenant context is set. A context set to some other tenant yields none
      # and does not query that other tenant. A row drops out only when status
      # is terminal, the latest history row for the same tenant has that
      # to_status and a matching reason, the history row count equals that
      # latest sequence, sequence 1 is from nothing to initiated, and every
      # later row continues the previous row in status and time. Anything
      # else stays listed. A blank or non-string argument raises
      # ArgumentError.
      def open_loops(tenant_identifier:)
        raise ArgumentError, "tenant_identifier is required" if blank_tenant_argument?(tenant_identifier)
        return none if foreign_tenant_context?(tenant_identifier)

        # Binds, in order: latest row, max sequence, row count, previous row,
        # opening row, linked row, predecessor row.
        unscoped
          .where(tenant_identifier: tenant_identifier)
          .where(open_loop_sql, *Array.new(7, tenant_identifier))
          .order(created_at: :asc, id: :asc)
      end

      private

      def require_current_tenant!
        return unless TenantContext.current_tenant_identifier.nil?

        raise MissingTenantContextError, "current_tenant_identifier not set"
      end

      def positional_attributes!(attributes)
        unless attributes.is_a?(::Hash)
          raise ArgumentError, "initiate! accepts a Hash or keywords"
        end

        attributes.symbolize_keys
      end

      def blank_tenant_argument?(tenant_identifier)
        return true unless tenant_identifier.is_a?(::String)

        tenant_identifier.strip.empty?
      end

      def foreign_tenant_context?(tenant_identifier)
        current = TenantContext.current_tenant_identifier
        !current.nil? && current != tenant_identifier
      end

      # Leave the list only for a terminal status whose latest history row,
      # in this tenant, repeats that status with a matching reason, whose
      # history has no sequence gap (the row count equals that latest
      # sequence), whose sequence 1 row is from null to initiated, and in
      # which no row after sequence 1 is a broken link. A row is a broken
      # link unless a row at the sequence before it has to_status equal to
      # its from_status and an occurred_at no later than its own, and both
      # occurred_at values are finite. A null in any of those columns makes
      # the comparison not true, and an 'infinity' or '-infinity'
      # occurred_at on either row fails isfinite, so the link counts as
      # broken and the referral stays listed. The latest-row
      # continuity check is kept though the broken-link check covers it.
      # Every subquery filters on tenant_identifier. Check constraints
      # enforce each row's own edge (null from_status with to_status
      # initiated, or an allowed pair), the reason for that destination, and
      # from_status null exactly on sequence 1. They do not enforce a
      # gap-free chain, that a row continues the previous one, or time order.
      def open_loop_sql
        terminals = quote_list(TERMINAL_STATUSES)
        <<~SQL.squish
          NOT (
            corvid_community_referrals.status IN (#{terminals})
            AND EXISTS (
              SELECT 1
              FROM corvid_community_referral_transitions AS latest
              WHERE #{history_row_scope_sql("latest")}
                AND latest.to_status = corvid_community_referrals.status
                AND #{latest_row_reason_sql}
                AND latest.sequence = (#{max_history_sequence_sql})
                AND latest.sequence = (#{history_row_count_sql})
                AND (
                  latest.sequence = 1
                  OR latest.from_status = (#{previous_to_status_sql})
                )
            )
            AND EXISTS (#{opening_history_row_sql})
            AND NOT EXISTS (#{broken_history_link_sql})
          )
        SQL
      end

      def opening_history_row_sql
        <<~SQL.squish
          SELECT 1
          FROM corvid_community_referral_transitions AS opening
          WHERE #{history_row_scope_sql("opening")}
            AND opening.sequence = 1
            AND opening.from_status IS NULL
            AND opening.to_status = 'initiated'
        SQL
      end

      # A row after sequence 1 with no predecessor it continues in status
      # and time. NULLs make the inner match fail, and a non-finite
      # occurred_at on either row fails isfinite, so both count as broken.
      def broken_history_link_sql
        <<~SQL.squish
          SELECT 1
          FROM corvid_community_referral_transitions AS linked
          WHERE #{history_row_scope_sql("linked")}
            AND linked.sequence > 1
            AND NOT EXISTS (
              SELECT 1
              FROM corvid_community_referral_transitions AS predecessor
              WHERE #{history_row_scope_sql("predecessor")}
                AND predecessor.sequence = linked.sequence - 1
                AND predecessor.to_status = linked.from_status
                AND isfinite(predecessor.occurred_at)
                AND isfinite(linked.occurred_at)
                AND predecessor.occurred_at <= linked.occurred_at
            )
        SQL
      end

      def max_history_sequence_sql
        <<~SQL.squish
          SELECT MAX(prior.sequence)
          FROM corvid_community_referral_transitions AS prior
          WHERE #{history_row_scope_sql("prior")}
        SQL
      end

      def history_row_count_sql
        <<~SQL.squish
          SELECT COUNT(*)
          FROM corvid_community_referral_transitions AS counted
          WHERE #{history_row_scope_sql("counted")}
        SQL
      end

      def previous_to_status_sql
        <<~SQL.squish
          SELECT previous.to_status
          FROM corvid_community_referral_transitions AS previous
          WHERE #{history_row_scope_sql("previous")}
            AND previous.sequence = latest.sequence - 1
        SQL
      end

      def history_row_scope_sql(table)
        <<~SQL.squish
          #{table}.community_referral_id = corvid_community_referrals.id
          AND #{table}.tenant_identifier = corvid_community_referrals.tenant_identifier
          AND #{table}.tenant_identifier = ?
        SQL
      end

      def latest_row_reason_sql
        declined = quote_list(DECLINE_REASONS)
        unreachable = quote_list(UNREACHABLE_REASONS)
        <<~SQL.squish
          (
            (latest.to_status = 'declined' AND latest.reason_code IN (#{declined}))
            OR (latest.to_status = 'unable_to_reach' AND latest.reason_code IN (#{unreachable}))
            OR (latest.to_status NOT IN ('declined', 'unable_to_reach') AND latest.reason_code IS NULL)
          )
        SQL
      end

      def quote_list(values)
        values.map { |value| connection.quote(value) }.join(", ")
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
    # scope cannot widen the read. Raises when no tenant is set, and when
    # the context is a different tenant, same as transition!.
    def history
      require_transition_context!
      CommunityReferralTransition.unscoped
        .where(tenant_identifier: tenant_identifier, community_referral_id: id)
        .order(:sequence)
    end

    # True only when status is delivered or outcome_recorded, a delivered
    # row is in a consistent history, and the status column agrees with the
    # latest row. A bad chain is not a delivery. Requires this referral's
    # tenant context.
    def delivery_recorded?
      require_transition_context!
      return false unless status == "delivered" || status == "outcome_recorded"

      status_confirmed? && history.exists?(to_status: "delivered")
    end

    # Persisted, with a contiguous allowed chain whose latest to_status is
    # the status column, whose reasons match each destination, and whose
    # occurred_at never decreases. A gap, a bad opening, a bad reason, a
    # backwards time, or a disagreement is not confirmed. Requires this
    # referral's tenant context.
    def status_confirmed?
      require_transition_context!
      return false unless persisted?
      return false unless consistent_history_chain?

      latest_history_status == status
    end

    def initialize_dup(other)
      super
      clear_copied_write_permits
    end

    def initialize_clone(other)
      super
      clear_copied_write_permits
    end

    # load_defaults 8.1 raises when a persisted record is assigned an
    # attr_readonly column. Keep the value in memory so the immutable-list
    # validation and before_update still refuse a real change, and a same-value
    # update still succeeds. update_columns still rejects these columns.
    def write_attribute(attr_name, value)
      name = attr_name.to_s
      name = self.class.attribute_aliases[name] || name
      name = @primary_key if name == "id" && @primary_key
      _write_attribute(name, value)
    end

    def _write_attribute(attr_name, value)
      if new_record? || !self.class.readonly_attribute?(attr_name.to_s)
        super
      else
        @attributes.write_from_user(attr_name.to_s, value)
      end
    end

    def update_attribute(name, value)
      public_send("#{name}=", value)
      save(validate: false)
    end

    def update_attribute!(name, value)
      public_send("#{name}=", value)
      save!(validate: false)
    end

    private

    def permit_initiate!
      @creating_via_initiate = true
    end

    def clear_initiate_permit
      @creating_via_initiate = false
    end

    def clear_copied_write_permits
      @creating_via_initiate = false
      @status_change_via_transition = false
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
      require_transition_context!
      history.reorder(sequence: :desc).pick(:to_status)
    end

    def consistent_history_chain?
      require_transition_context!
      rows = history_chain_rows
      return false if rows.empty?
      return false unless rows.map { |row| row[:sequence] } == (1..rows.size).to_a

      rows.each_with_index.all? { |row, index| history_step_allowed?(row, index.zero? ? nil : rows[index - 1]) }
    end

    def history_chain_rows
      columns = [ :sequence, :from_status, :to_status, :reason_code, :occurred_at ]
      history.pluck(*columns).map do |sequence, from_status, to_status, reason_code, occurred_at|
        { sequence:, from_status:, to_status:, reason_code:, occurred_at: }
      end.sort_by { |row| row[:sequence] }
    end

    def history_step_allowed?(row, previous)
      return false unless reason_matches_destination?(row[:to_status], row[:reason_code])

      if previous.nil?
        row[:from_status].nil? && row[:to_status] == "initiated"
      else
        continues_previous_step?(row, previous)
      end
    end

    def continues_previous_step?(row, previous)
      row[:from_status] == previous[:to_status] &&
        ALLOWED_TRANSITIONS.fetch(row[:from_status], []).include?(row[:to_status]) &&
        occurred_at_does_not_decrease?(row[:occurred_at], previous[:occurred_at])
    end

    # Fails closed: nil, or a non-finite value such as the Float infinity
    # Rails loads for PostgreSQL 'infinity' and '-infinity', is not a
    # checkable instant, so the step is not confirmed.
    def occurred_at_does_not_decrease?(occurred_at, previous_occurred_at)
      finite_time?(occurred_at) && finite_time?(previous_occurred_at) &&
        occurred_at >= previous_occurred_at
    end

    def finite_time?(value)
      value.is_a?(::ActiveSupport::TimeWithZone) || value.is_a?(::Time)
    end

    def reason_matches_destination?(to_status, reason_code)
      case to_status
      when "declined"
        DECLINE_REASONS.include?(reason_code)
      when "unable_to_reach"
        UNREACHABLE_REASONS.include?(reason_code)
      else
        reason_code.nil?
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
