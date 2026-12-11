# frozen_string_literal: true

module Corvid
  # A social care referral: one patient's need, from screening through close.
  # Codes only. Screen, identify a need, route to a community resource, record
  # the connection and the need outcome, then close.
  #
  # Separate from a PRC referral: no budget, no medical priority, and no
  # authorization.
  #
  # identify_need!, route!, record_outcome!, and close! write lifecycle state.
  # Each refuses when the row has unsaved changes, takes a row lock, and
  # checks its precondition on that locked row. A direct save may change
  # those columns only when the change is exactly one of those transitions
  # and the values this record loaded already meet that precondition. Any
  # persisted save that changes a lifecycle column reads the current row
  # under a lock inside the save transaction and compares it with the values
  # this record loaded, including part2_restricted. A missing row, or any
  # difference, adds an error and writes nothing. Transitions use that same
  # check; they already hold the lock, so it passes. A closed referral
  # cannot be changed. part2_restricted stays derived from the need category.
  #
  # part2_restricted fails closed. It is true unless the need category is
  # present and is not a Part 2 possible category (behavioral health or
  # substance use treatment). An assigned flag is ignored, so a missing
  # category is never treated as safe to share.
  #
  # Nothing in this slice is disclosed outside the tenant. Routing a Part 2
  # possible referral to an outside organisation is refused until a consent
  # and disclosure decision exists, and this model makes no outside call.
  class SocialCareReferral < ::ActiveRecord::Base
    self.table_name = "corvid_social_care_referrals"

    include TenantScoped

    NEED_CATEGORIES = %w[housing food transportation behavioral_health substance_use_treatment].freeze
    PART2_POSSIBLE_CATEGORIES = %w[behavioral_health substance_use_treatment].freeze
    STATUSES = %w[screened need_identified routed outcome_recorded closed].freeze
    CONNECTION_OUTCOMES = %w[connected not_connected].freeze
    NEED_OUTCOMES = %w[met partially_met not_met not_determined].freeze
    CLOSURE_REASONS = %w[no_need_identified patient_declined no_resource_available loop_closed].freeze

    # no_need_identified only from screened. patient_declined and
    # no_resource_available from screened, need_identified, or routed.
    # loop_closed only from outcome_recorded. Closed is terminal.
    CLOSE_FROM = {
      "no_need_identified" => %w[screened].freeze,
      "patient_declined" => %w[screened need_identified routed].freeze,
      "no_resource_available" => %w[screened need_identified routed].freeze,
      "loop_closed" => %w[outcome_recorded].freeze
    }.freeze

    # Columns a brand-new row must leave unset. Status is screened, not nil.
    BARE_COLUMNS = %w[
      need_category community_resource_identifier connection_outcome need_outcome
      closure_reason routed_at outcome_recorded_at closed_at
    ].freeze

    IMMUTABLE_COLUMNS = (
      %w[status] + BARE_COLUMNS + %w[tenant_identifier facility_identifier patient_identifier]
    ).freeze

    # update_columns / update_column cannot write these. part2_restricted is
    # derived, so it is guarded here even though a save overwrites it. A
    # persisted save that changes a lifecycle column also compares this set
    # with the locked row.
    GUARDED_UPDATE_COLUMNS = (IMMUTABLE_COLUMNS + %w[part2_restricted]).freeze

    TRANSITION_COLUMNS = {
      identify_need: %w[status need_category].freeze,
      route: %w[status community_resource_identifier routed_at].freeze,
      record_outcome: %w[status connection_outcome need_outcome outcome_recorded_at].freeze,
      close: %w[status closure_reason closed_at].freeze
    }.freeze

    # Sorted, so a direct save can be compared to exactly one transition.
    IDENTIFY_WRITE = %w[need_category status].freeze
    ROUTE_WRITE = %w[community_resource_identifier routed_at status].freeze
    OUTCOME_WRITE = %w[connection_outcome need_outcome outcome_recorded_at status].freeze
    CLOSE_WRITE = %w[closed_at closure_reason status].freeze

    PART2_ROUTE_ERROR =
      "routing a Part 2 possible referral to an outside organisation " \
      "needs a consent decision not available in this slice"

    STALE_ROW_ERROR = "referral changed since it was loaded; reload and try again"

    validates :patient_identifier, presence: true
    validates :status, inclusion: { in: STATUSES }
    validates :need_category, inclusion: { in: NEED_CATEGORIES }, allow_nil: true
    validates :connection_outcome, inclusion: { in: CONNECTION_OUTCOMES }, allow_nil: true
    validates :need_outcome, inclusion: { in: NEED_OUTCOMES }, allow_nil: true
    validates :closure_reason, inclusion: { in: CLOSURE_REASONS }, allow_nil: true
    validate :need_category_required_for_status
    validate :need_category_immutable
    validate :community_resource_absent_when_part2
    validate :guard_direct_writes

    before_validation :strip_patient_identifier
    before_validation :fill_screened_status, on: :create
    before_validation :clear_blank_community_resource
    before_validation :derive_part2_restricted
    before_update :refuse_stale_lifecycle_write

    def identify_need!(category)
      errors.clear
      return false if block_unsaved_changes?

      value = code_in(category, NEED_CATEGORIES)
      return refuse(:need_category, code_message(category)) if value.nil?

      locked_transition(:identify_need, status: "need_identified", need_category: value) do
        screened? || refuse(:base, "can only be identified from screened")
      end
    end

    def route!(identifier)
      errors.clear
      return false if block_unsaved_changes?

      value = stripped(identifier)
      return refuse(:community_resource_identifier, "can't be blank") if value.nil?

      attrs = { status: "routed", community_resource_identifier: value, routed_at: Time.current }
      locked_transition(:route, attrs) { route_allowed? }
    end

    def record_outcome!(connection:, need:)
      errors.clear
      return false if block_unsaved_changes?

      connection_value = code_in(connection, CONNECTION_OUTCOMES)
      need_value = code_in(need, NEED_OUTCOMES)
      return refuse_outcome(connection, connection_value, need, need_value) unless connection_value && need_value

      locked_transition(:record_outcome, outcome_attributes(connection_value, need_value)) do
        routed? || refuse(:base, "can only record an outcome from routed")
      end
    end

    def close!(reason)
      errors.clear
      return false if block_unsaved_changes?

      value = code_in(reason, CLOSURE_REASONS)
      return refuse(:closure_reason, code_message(reason)) if value.nil?

      locked_transition(:close, status: "closed", closure_reason: value, closed_at: Time.current) do
        CLOSE_FROM.fetch(value).include?(status) || refuse(:base, "cannot close from #{status}")
      end
    end

    # update_column calls update_columns. Bulk update_all and raw SQL are
    # outside the model's reach and are backstopped by the check constraints
    # on corvid_social_care_referrals.
    def update_columns(attributes)
      refused = attributes.keys.map(&:to_s) & GUARDED_UPDATE_COLUMNS
      if refused.any?
        raise ActiveRecord::ActiveRecordError, "cannot update #{refused.join(', ')} directly"
      end

      super
    end

    private

    def screened?
      status == "screened"
    end

    def need_identified?
      status == "need_identified"
    end

    def routed?
      status == "routed"
    end

    def closed?
      status == "closed"
    end

    def fill_screened_status
      self.status = "screened" if status.blank?
    end

    def strip_patient_identifier
      return unless patient_identifier.is_a?(String)

      self.patient_identifier = patient_identifier.strip
    end

    def clear_blank_community_resource
      return unless community_resource_identifier.is_a?(String)
      return unless community_resource_identifier.strip.empty?

      self.community_resource_identifier = nil
    end

    # True unless the category is present and outside PART2_POSSIBLE_CATEGORIES.
    # Assigned values are overwritten, including an explicit false.
    def derive_part2_restricted
      shareable = need_category.present? && PART2_POSSIBLE_CATEGORIES.exclude?(need_category)
      self.part2_restricted = !shareable
    end

    # Mirrors corvid_social_care_referrals_need_category_required_check.
    # Closed may lack a category when the referral never left screened.
    def need_category_required_for_status
      return if screened? || closed?
      return if need_category.present?

      errors.add(:need_category, "must be set unless the referral is screened or closed")
    end

    def need_category_immutable
      return unless persisted? && will_save_change_to_need_category?
      return if attribute_in_database("need_category").nil?

      errors.add(:need_category, "cannot change once set")
    end

    def community_resource_absent_when_part2
      return unless part2_restricted
      return if community_resource_identifier.blank?

      errors.add(:community_resource_identifier, "cannot be set on a Part 2 referral")
    end

    def guard_direct_writes
      guard_tenant_context
      return guard_bare_create if new_record?
      return guard_closed_immutable if closed_in_database?

      guard_open_lifecycle
    end

    def guard_tenant_context
      context = Corvid::TenantContext.current_tenant_identifier
      return if tenant_identifier == context

      errors.add(:tenant_identifier, "must match the current tenant")
    end

    def guard_bare_create
      errors.add(:status, "must be screened") unless status == "screened"
      BARE_COLUMNS.each do |column|
        errors.add(column, "must be blank") unless self[column].nil?
      end
    end

    def guard_closed_immutable
      return unless has_changes_to_save?

      errors.add(:base, "closed referral cannot be changed")
    end

    def closed_in_database?
      persisted? && attribute_in_database("status") == "closed"
    end

    def guard_open_lifecycle
      changed = changed_immutable_columns
      return if changed.empty?
      return if columns_allowed?(changed)

      changed.each { |column| errors.add(column, "cannot change except through a transition") }
    end

    def changed_immutable_columns
      IMMUTABLE_COLUMNS.select { |column| will_save_change_to_attribute?(column) }
    end

    # Inside the save transaction, so the row lock is held until commit.
    # Transitions already hold that lock; this is the same comparison, not
    # a second path. A missing row or any loaded value that is no longer
    # stored refuses the save and writes nothing.
    def refuse_stale_lifecycle_write
      return if changed_immutable_columns.empty?
      return if loaded_lifecycle_row_current?

      errors.add(:base, STALE_ROW_ERROR)
      throw(:abort)
    end

    def loaded_lifecycle_row_current?
      current = locked_lifecycle_values
      current && lifecycle_values_match?(current)
    end

    def locked_lifecycle_values
      self.class.unscoped
        .where(id: id, tenant_identifier: tenant_identifier)
        .lock
        .pick(*GUARDED_UPDATE_COLUMNS)
    end

    def lifecycle_values_match?(current)
      GUARDED_UPDATE_COLUMNS.zip(current).all? do |column, value|
        attribute_in_database(column) == value
      end
    end

    # The marker is set only inside a transition, after the row lock.
    # A direct save has no marker. It is accepted only when the changed
    # columns are exactly one transition and the values this record
    # loaded meet the same precondition. refuse_stale_lifecycle_write
    # then refuses the write when the current row is no longer that one.
    def columns_allowed?(changed)
      allowed = @allowed_transition_columns
      return changed.all? { |column| allowed.include?(column) } if allowed

      direct_transition?(changed)
    end

    def direct_transition?(changed)
      case changed.sort
      when IDENTIFY_WRITE then direct_identify?
      when ROUTE_WRITE then direct_route?
      when OUTCOME_WRITE then direct_outcome?
      when CLOSE_WRITE then direct_close?
      else false
      end
    end

    def direct_identify?
      attribute_in_database("status") == "screened" &&
        status == "need_identified" &&
        NEED_CATEGORIES.include?(need_category)
    end

    def direct_route?
      return false if part2_restricted

      attribute_in_database("status") == "need_identified" &&
        status == "routed" &&
        community_resource_identifier.present? &&
        routed_at.present?
    end

    def direct_outcome?
      attribute_in_database("status") == "routed" &&
        status == "outcome_recorded" &&
        CONNECTION_OUTCOMES.include?(connection_outcome) &&
        NEED_OUTCOMES.include?(need_outcome) &&
        outcome_recorded_at.present?
    end

    def direct_close?
      reason = closure_reason
      return false unless status == "closed" && closed_at.present? && CLOSE_FROM.key?(reason)

      CLOSE_FROM.fetch(reason).include?(attribute_in_database("status"))
    end

    def block_unsaved_changes?
      return false unless persisted? && changed?

      errors.add(:base, "cannot transition with unsaved changes")
      reload_keeping_errors
      true
    end

    def locked_transition(name, attributes)
      return refuse(:base, "cannot transition a new record") unless persisted?

      saved = false
      assigned = false
      transaction do
        lock!
        next unless yield

        assigned = true
        saved = write_transition(name, attributes)
      end
      reload_keeping_errors if assigned && !saved
      saved
    end

    def write_transition(name, attributes)
      @allowed_transition_columns = TRANSITION_COLUMNS.fetch(name)
      assign_attributes(attributes)
      save
    ensure
      @allowed_transition_columns = nil
    end

    def outcome_attributes(connection_value, need_value)
      {
        status: "outcome_recorded",
        connection_outcome: connection_value,
        need_outcome: need_value,
        outcome_recorded_at: Time.current
      }
    end

    def route_allowed?
      return refuse(:base, "can only route from need_identified") unless need_identified?
      return refuse(:base, PART2_ROUTE_ERROR) if part2_restricted

      true
    end

    def reload_keeping_errors
      snapshot = errors.to_hash(false)
      reload
      return if errors.any?

      snapshot.each do |attribute, messages|
        messages.each { |message| errors.add(attribute, message) }
      end
    end

    def refuse(attribute, message)
      errors.add(attribute, message)
      false
    end

    def refuse_outcome(connection, connection_value, need, need_value)
      errors.add(:connection_outcome, code_message(connection)) if connection_value.nil?
      errors.add(:need_outcome, code_message(need)) if need_value.nil?
      false
    end

    def code_in(value, allowed)
      text = stripped(value)
      return if text.nil?
      return unless allowed.include?(text)

      text
    end

    def stripped(value)
      return unless value.is_a?(String)

      text = value.strip
      text.empty? ? nil : text
    end

    def code_message(value)
      stripped(value).nil? ? "can't be blank" : "is not included in the list"
    end
  end
end
