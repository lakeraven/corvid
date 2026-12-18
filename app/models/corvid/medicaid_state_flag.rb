# frozen_string_literal: true

module Corvid
  # corvid#420: a state Medicaid work-reporting or six-month renewal flag
  # recorded for a person. An open flag has cleared_at nil. The flag does
  # not set exemption status; that stays on MedicaidExemptionRecord, and a
  # missing exemption record stays unknown.
  #
  # A new row must carry the current tenant, including under
  # save(validate: false). A missing tenant, an unset context, or a
  # different tenant refuses the insert. Relation-level bulk SQL
  # (insert_all, upsert_all) remains outside that guard.
  #
  # A saved flag cannot change tenant. update, update_column,
  # update_columns, and save(validate: false) refuse the change.
  # Bulk relation SQL (update_all) remains outside that guard.
  class MedicaidStateFlag < ::ActiveRecord::Base
    self.table_name = "corvid_medicaid_state_flags"

    include TenantScoped

    # Same set as the corvid_medicaid_state_flags_flag_type_check constraint.
    FLAG_TYPES = %w[work_reporting six_month_renewal].freeze

    validates :flag_type, presence: true, inclusion: { in: FLAG_TYPES }
    validates :person_identifier, :flagged_on, :recorded_by_identifier, presence: true
    validate :tenant_identifier_matches_current_context, if: :new_record?
    validate :tenant_identifier_unchanged, on: :update

    before_validation :strip_person_identifier
    before_create :refuse_cross_tenant_create
    before_update :refuse_tenant_change

    scope :open, -> { where(cleared_at: nil) }

    # person_identifier and source_token are PHI-bearing. Keep them out of inspect.
    self.filter_attributes += %w[person_identifier source_token]

    # update_column calls this, and neither runs validations or callbacks.
    # On a saved flag, any write that names tenant_identifier is refused,
    # whatever the host sets for raise_on_assign_to_attr_readonly.
    def update_columns(attributes)
      if persisted? && attributes.to_h.transform_keys(&:to_s).key?("tenant_identifier")
        raise ActiveRecord::ActiveRecordError, "tenant_identifier cannot be changed on a saved #{self.class}"
      end

      super
    end

    private

    def tenant_identifier_matches_current_context
      return if tenant_matches_current_context?

      errors.add(:tenant_identifier, "must equal the current tenant")
    end

    # save(validate: false) skips validations. The insert still stops when the
    # tenant is missing, the context is unset, or they differ. Bulk SQL
    # (insert_all, upsert_all) never runs this callback.
    def refuse_cross_tenant_create
      return if tenant_matches_current_context?

      unless errors.added?(:tenant_identifier, "must equal the current tenant")
        errors.add(:tenant_identifier, "must equal the current tenant")
      end
      throw :abort
    end

    def tenant_identifier_unchanged
      errors.add(:tenant_identifier, "cannot be changed") if tenant_identifier_changed?
    end

    # save(validate: false) skips validations. The update still stops when
    # tenant_identifier would change. Bulk SQL (update_all) never runs this
    # callback.
    def refuse_tenant_change
      return unless tenant_identifier_changed?

      unless errors.added?(:tenant_identifier, "cannot be changed")
        errors.add(:tenant_identifier, "cannot be changed")
      end
      throw :abort
    end

    # Nil on either side is not a match.
    def tenant_matches_current_context?
      current = Corvid::TenantContext.current_tenant_identifier
      !tenant_identifier.nil? && !current.nil? && tenant_identifier == current
    end

    # Strings only. Leading and trailing Unicode whitespace is removed, the
    # same set as String#blank? and the person_identifier CHECK. A blank
    # required identifier stays blank so presence validation refuses it.
    # String#strip is not used: it leaves NBSP and ideographic space.
    def strip_person_identifier
      value = person_identifier
      return unless value.is_a?(String)

      self.person_identifier = UnicodeWhitespace.strip_edges(value)
    end
  end
end
