# frozen_string_literal: true

module Corvid
  # A referral handed to a community organisation (corvid#411). Codes only:
  # no free-text column.
  #
  # Created only through initiate! (corvid#1140), which writes the opening
  # history row in the same savepoint, in the current tenant, ignoring any
  # relation scope it is called on. Plain create, save(validate: false),
  # dup and clone cannot persist a referral: the create permit is set only
  # inside initiate!, cleared when the insert finishes, and not carried by
  # dup or clone.
  #
  # Status starts at "initiated". In this slice nothing can change it:
  # assignment, update, update_attribute and save(validate: false) are
  # refused, and transition! follows in corvid#1142. tenant_identifier,
  # referral_identifier, patient_identifier,
  # receiving_organization_identifier and created_at are immutable after
  # create. facility_identifier may change.
  #
  # destroy, instance delete, update_column(s) and counter updates are
  # refused. Class-level writes such as Model.delete, insert_all, update_all
  # and delete_all bypass the model; the database constraints still refuse a
  # row that breaks the lifecycle rules, and the foreign key blocks deleting
  # a referral that has history.
  class CommunityReferral < Corvid::ApplicationRecord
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

    # restrict, not destroy: the history is the evidence of what happened.
    # destroy is refused either way.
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
    validate :status_unchanged, on: :update
    validate :immutable_identifiers_unchanged, on: :update

    before_create :abort_unless_initiating
    after_create :clear_initiate_permit
    before_update :abort_disallowed_update
    before_destroy { throw(:abort) }

    class << self
      # Creates the referral and sequence 1 (from nothing to initiated) in
      # one savepoint, always in the current tenant whatever relation it is
      # called on. Raises before any write when no tenant is set.
      # Takes keywords, or one Hash of the same keys. Any other positional
      # argument raises ArgumentError.
      def initiate!(attributes = nil, **keywords)
        keywords = positional_attributes!(attributes).merge(keywords) unless attributes.nil?
        initiate_with!(**keywords)
      end

      # Unknown or missing keys raise ArgumentError, as keywords do.
      def initiate_with!(referral_identifier:, patient_identifier:, receiving_organization_identifier:,
                         actor_identifier:, facility_identifier: nil, occurred_at: Time.current)
        tenant = require_current_tenant!
        referral = nil
        transaction(requires_new: true) do
          # unscoped: a caller's relation on this model or the history model
          # must not supply tenant_identifier, created_at or any other column
          # through scope_for_create. A scope mechanism unscoped misses is
          # caught by refuse_server_assigned_columns! before the insert.
          unscoped do
            referral = create!(
              tenant_identifier: tenant,
              referral_identifier: referral_identifier,
              patient_identifier: patient_identifier,
              receiving_organization_identifier: receiving_organization_identifier,
              facility_identifier: facility_identifier,
              status: "initiated"
            ) do |record|
              referral = record
              refuse_server_assigned_columns!(record)
              record.send(:permit_initiate!)
            end
          end
          unless referral.tenant_identifier == tenant
            raise ::ActiveRecord::RecordNotSaved.new("referral written outside the current tenant", referral)
          end

          referral.send(:record_initial_transition!, actor_identifier:, occurred_at:)
          referral
        end
      ensure
        referral&.send(:clear_initiate_permit)
      end

      # increment! and decrement! write through here and skip callbacks.
      def update_counters(*)
        raise ::ActiveRecord::ReadOnlyRecord, "#{name} is marked as readonly"
      end

      private

      # id, created_at and updated_at are assigned by the database and the
      # insert, never by the caller. A new record that already holds one
      # came from a scope, so refuse it before anything is written.
      def refuse_server_assigned_columns!(record)
        assigned = %w[id created_at updated_at].reject { |name| record.read_attribute(name).nil? }
        return if assigned.empty?

        raise ::ActiveRecord::RecordNotSaved.new(
          "#{record.class.name} #{assigned.join(', ')} must not be set before insert", record
        )
      end

      # Returns the current tenant, or raises when none is set.
      def require_current_tenant!
        tenant = TenantContext.current_tenant_identifier
        raise MissingTenantContextError, "current_tenant_identifier not set" if tenant.nil?

        tenant
      end

      def positional_attributes!(attributes)
        unless attributes.is_a?(::Hash)
          raise ArgumentError, "initiate! accepts a Hash or keywords"
        end

        attributes.symbolize_keys
      end
    end

    def initialize_dup(other)
      super
      clear_initiate_permit
    end

    def initialize_clone(other)
      super
      clear_initiate_permit
    end

    # load_defaults 8.1 raises when a persisted record is assigned an
    # attr_readonly column. Keep the value in memory so the immutable-list
    # validation and before_update still refuse a real change, and a same-value
    # update still succeeds.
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

    # Rails raises on an attr_readonly name before saving; return false
    # through the same refusal as save(validate: false) instead.
    def update_attribute(name, value)
      public_send("#{name}=", value)
      save(validate: false)
    end

    def update_attribute!(name, value)
      public_send("#{name}=", value)
      save!(validate: false)
    end

    # update_column and update_columns skip validations and callbacks, so
    # they could move status. Refuse them.
    def update_columns(*)
      raise ::ActiveRecord::ReadOnlyRecord, "#{self.class.name} columns cannot be written directly"
    end

    # delete skips callbacks, so refuse it here.
    def delete
      raise ::ActiveRecord::ReadOnlyRecord, "#{self.class.name} is marked as readonly"
    end

    private

    def permit_initiate!
      @creating_via_initiate = true
    end

    def clear_initiate_permit
      @creating_via_initiate = false
    end

    def initiating?
      @creating_via_initiate == true
    end

    # Opening history row: sequence 1, from nothing to initiated.
    def record_initial_transition!(actor_identifier:, occurred_at:)
      writing_history do
        # Built with new, not transitions.create!: the association merges an
        # all-queries scope that unscoped does not clear, while new reads only
        # the current scope, which unscoped empties.
        CommunityReferralTransition.unscoped do
          row = CommunityReferralTransition.new(
            community_referral: self,
            tenant_identifier: tenant_identifier,
            sequence: 1,
            from_status: nil,
            to_status: "initiated",
            actor_identifier: actor_identifier,
            occurred_at: occurred_at,
            reason_code: nil
          )
          self.class.send(:refuse_server_assigned_columns!, row)
          row.save!
        end
      end
      transitions.reset
    end

    def writing_history(&block)
      CommunityReferralTransition.send(:with_referral_authority, self, &block)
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

    def status_unchanged
      return unless will_save_change_to_status?

      errors.add(:status, "cannot be changed")
    end

    def immutable_identifiers_unchanged
      IMMUTABLE_IDENTIFIERS.each do |name|
        next unless will_save_change_to_attribute?(name)

        errors.add(name.to_sym, "cannot be changed")
      end
    end

    def abort_disallowed_update
      return unless will_save_change_to_status? || immutable_identifier_changed?

      throw(:abort)
    end

    def immutable_identifier_changed?
      IMMUTABLE_IDENTIFIERS.any? { |name| will_save_change_to_attribute?(name) }
    end
  end
end
