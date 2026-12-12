# frozen_string_literal: true

module Corvid
  # A tenant-scoped FHIR ConceptMap: one canonical url (and optional
  # version) from a source code system to a different target code system.
  #
  # version nil means the map is unversioned. Two unversioned maps with
  # the same tenant and url are the same map and are refused. When
  # version is present it is a non-blank String equal to its own strip.
  # name nil means no name was recorded.
  #
  # Absence of elements is not a translation. No element for a code
  # means no mapping was recorded, never that the code is equivalent
  # to another code. A nil target code on an element is allowed only
  # when equivalence is unmatched, and that is an explicit non-match.
  #
  # url, status, source_system, and target_system must be Strings equal
  # to their own strip. version is nil or a non-blank String equal to
  # its own strip. A number, a symbol, or a padded value is refused,
  # not coerced and not stored trimmed.
  #
  # Writes are fail closed on tenant. tenant_identifier must equal the
  # current tenant context; a row with another tenant is invalid. No
  # context, a different assigned tenant, or a different stored tenant
  # raises before the write. The stored tenant is read from the
  # database at the time of the write, not from the loaded attributes,
  # and a row that is no longer stored is refused, never taken as
  # permission. Guarded record writes: save and save! (including
  # save(validate: false)), update_columns, update_column, touch,
  # destroy, destroy!, and delete; destroy_all destroys each record and
  # so passes the destroy guard. Guarded relation writes, on every
  # relation class of this model and of its subclasses: insert_all,
  # insert_all!, upsert_all (and insert, insert!, upsert), and
  # update_all. Bulk upsert accepts only on_duplicate :skip, :raise, or
  # :update, never raw SQL, and update_only may not name a locked
  # column.
  #
  # Not guarded: relation-level delete_all (and Model.delete(id) or
  # delete_by, which call it). Test cleanup relies on
  # unscoped.delete_all. Raw SQL is outside the model; the composite
  # foreign key on elements still holds there.
  #
  # Absence of a tenant context is never permission to write.
  class ConceptMap < ::ActiveRecord::Base
    # A write that would store, move, or change a row outside the
    # current tenant context. No context at all raises
    # Corvid::MissingTenantContextError instead. Either way nothing is
    # written.
    class TenantWriteError < ::ActiveRecord::ActiveRecordError; end

    # Tenant write guards shared by ConceptMap and ConceptMapElement.
    # The including model lists in TENANT_LOCKED_COLUMNS the columns
    # update_all may never assign, and may override
    # refuse_column_writes! and guard_bulk_insert for model rules.
    module TenantWrites
      extend ActiveSupport::Concern

      RELATION_CLASSES = [
        ::ActiveRecord::Relation,
        ::ActiveRecord::AssociationRelation,
        ::ActiveRecord::Associations::CollectionProxy,
        (::ActiveRecord::DisableJoinsAssociationRelation if defined?(::ActiveRecord::DisableJoinsAssociationRelation))
      ].compact.freeze

      # The only on_duplicate values a bulk write may carry. Raw SQL
      # (Arel.sql or a String) could assign any column and is refused.
      ON_DUPLICATE = %i[skip raise update].freeze

      # Every relation delegate class of the model gets the bulk guards.
      # Rails builds new delegate classes for each subclass, so this
      # runs again from inherited.
      def self.install_bulk_writes(model)
        RELATION_CLASSES.each { |klass| model.relation_delegate_class(klass).prepend(BulkWrites) }
      end

      # The current tenant, or MissingTenantContextError. A blank
      # tenant is no tenant.
      def self.current_tenant!(model)
        tenant = Corvid::TenantContext.current_tenant_identifier
        return tenant if tenant.is_a?(::String) && !tenant.strip.empty?

        raise Corvid::MissingTenantContextError, "current_tenant_identifier not set for #{model.name}"
      end

      def self.rows(attributes)
        Array.wrap(attributes).map { |row| row.to_h.stringify_keys }
      end

      # A row that names a tenant other than the current one. A nil
      # tenant is not a foreign tenant: a tenant scope fills it with
      # the current tenant, and without one the NOT NULL column
      # rejects it.
      def self.foreign_tenant_row?(row, tenant)
        value = row["tenant_identifier"]
        !value.nil? && value != tenant
      end

      # Bulk writes are relation methods (the class methods delegate to
      # `all`), so the guard sits on every relation class of the model:
      # Model.insert_all, Model.unscoped.update_all, and
      # map.elements.upsert_all all pass through it. insert, insert!,
      # and upsert call the guarded *_all methods. delete_all is not
      # overridden here and is not guarded.
      module BulkWrites
        def insert_all(attributes, **options)
          model.guard_bulk_insert(self, attributes, options.merge(on_duplicate: :skip), upsert: false) { super }
        end

        def insert_all!(attributes, **options)
          model.guard_bulk_insert(self, attributes, options.merge(on_duplicate: :raise), upsert: false) { super }
        end

        def upsert_all(attributes, **options)
          model.guard_bulk_insert(self, attributes, { on_duplicate: :update }.merge(options), upsert: true) { super }
        end

        def update_all(updates)
          model.refuse_bulk_update!(self, updates)
          super
        end
      end

      included do
        validate :tenant_identifier_matches_context
        before_save :refuse_save_outside_tenant!, prepend: true
        # prepend: true so this runs before any dependent: :destroy
        # callback removes children.
        before_destroy :refuse_stored_tenant!, prepend: true

        TenantWrites.install_bulk_writes(self)
      end

      class_methods do
        def inherited(subclass)
          super
          TenantWrites.install_bulk_writes(subclass)
        end

        # No row, as given or as the relation's scope will store it, may
        # carry another tenant. A caller's other tenant is refused,
        # never silently replaced by the scope. An upsert row
        # may not name the primary key, which would let ON CONFLICT
        # update another tenant's row.
        def guard_bulk_insert(relation, attributes, options, upsert:)
          tenant = TenantWrites.current_tenant!(self)
          refuse_bulk_options!(options)
          rows = TenantWrites.rows(attributes)
          refuse_upsert_primary_key!(rows) if upsert
          refuse_scope_tenant!(relation, tenant)
          if rows.any? { |row| TenantWrites.foreign_tenant_row?(row, tenant) }
            raise TenantWriteError, "bulk write row tenant_identifier does not match the current tenant"
          end

          yield
        end

        # The relation must be limited to the current tenant (the
        # default scope does that; unscoped does not), the updates must
        # be a Hash, and no locked column may be assigned.
        def refuse_bulk_update!(relation, updates)
          tenant = TenantWrites.current_tenant!(self)
          unless relation.where_values_hash["tenant_identifier"] == tenant
            raise TenantWriteError, "update_all must be limited to the current tenant"
          end
          raise TenantWriteError, "update_all accepts only a Hash of columns" unless updates.is_a?(Hash)

          locked = updates.keys.map(&:to_s) & self::TENANT_LOCKED_COLUMNS
          raise TenantWriteError, "update_all may not assign #{locked.join(', ')}" if locked.any?
        end

        private

        # on_duplicate must be one of ON_DUPLICATE, compared by
        # identity so a String "update" is not taken for :update.
        # update_only may not name a locked column, as a Symbol or a
        # String, alone or in an Array.
        def refuse_bulk_options!(options)
          on_duplicate = options[:on_duplicate]
          unless ON_DUPLICATE.any? { |allowed| on_duplicate.equal?(allowed) }
            raise TenantWriteError, "bulk write on_duplicate must be one of #{ON_DUPLICATE.join(', ')}"
          end

          locked = Array.wrap(options[:update_only]).map(&:to_s) & self::TENANT_LOCKED_COLUMNS
          raise TenantWriteError, "bulk upsert update_only may not name #{locked.join(', ')}" if locked.any?
        end

        def refuse_upsert_primary_key!(rows)
          return unless rows.any? { |row| row.key?(primary_key) }

          raise TenantWriteError, "bulk upsert rows may not name #{primary_key}"
        end

        def refuse_scope_tenant!(relation, tenant)
          scoped = relation.scope_for_create["tenant_identifier"]
          return if scoped.nil? || scoped == tenant

          raise TenantWriteError, "bulk write scope tenant_identifier does not match the current tenant"
        end
      end

      # Checked before the write, against both the stored tenant and
      # the new values.
      def update_columns(attributes)
        tenant = refuse_stored_tenant!
        changes = attributes.to_h.stringify_keys
        if changes.key?("tenant_identifier") && changes["tenant_identifier"] != tenant
          raise TenantWriteError, "tenant_identifier does not match the current tenant"
        end

        refuse_column_writes!(changes)
        super
      end

      def touch(*names, time: nil)
        refuse_stored_tenant!
        if names.map(&:to_s).include?("tenant_identifier")
          raise TenantWriteError, "tenant_identifier cannot be touched"
        end

        super
      end

      # delete skips callbacks, so the stored-tenant check is here.
      def delete
        refuse_stored_tenant!
        super
      end

      private

      # Model hook for update_columns; no extra rule by default.
      def refuse_column_writes!(_changes); end

      def tenant_identifier_matches_context
        current = Corvid::TenantContext.current_tenant_identifier
        return if current.is_a?(::String) && !current.strip.empty? && tenant_identifier == current

        errors.add(:tenant_identifier, "must match the current tenant")
      end

      # before_save runs even with validate: false.
      def refuse_save_outside_tenant!
        tenant = refuse_stored_tenant!
        return if tenant_identifier == tenant

        raise TenantWriteError, "tenant_identifier does not match the current tenant"
      end

      # Returns the current tenant. A persisted row must still be
      # stored under it. The tenant is read from the database, not
      # from the loaded attributes, which a caller can alter. A row
      # that is no longer stored reads as nil and is refused.
      def refuse_stored_tenant!
        tenant = TenantWrites.current_tenant!(self.class)
        if persisted? && stored_tenant_identifier != tenant
          raise TenantWriteError, "stored tenant_identifier does not match the current tenant"
        end

        tenant
      end

      def stored_tenant_identifier
        self.class.unscoped.where(self.class.primary_key => id_in_database).pick(:tenant_identifier)
      end
    end

    self.table_name = "corvid_concept_maps"

    include TenantScoped
    include TenantWrites

    # update_all may never assign these.
    TENANT_LOCKED_COLUMNS = %w[tenant_identifier].freeze

    # FHIR publication-status, in the order the terminology tests pin.
    # Same set as corvid_concept_maps_status_check.
    STATUSES = %w[draft active retired unknown].freeze

    has_many :elements,
      class_name: "Corvid::ConceptMapElement",
      dependent: :destroy,
      inverse_of: :concept_map

    validates :url, :status, :source_system, :target_system, presence: true
    validates :status, inclusion: { in: STATUSES }
    validates :url, uniqueness: { scope: [ :tenant_identifier, :version ] }
    validate :exact_required_strings
    validate :exact_version
    validate :systems_differ

    private

    EXACT_STRINGS = %i[url status source_system target_system].freeze

    def exact_required_strings
      EXACT_STRINGS.each { |attribute| refuse_unless_exact_string(attribute) }
    end

    def exact_version
      refuse_unless_exact_string(:version)
    end

    # Nil is allowed here. Required columns reject it separately via
    # presence. Anything else must be a non-blank String equal to its
    # own strip, read before the string column casts a number or a
    # symbol into text.
    def refuse_unless_exact_string(attribute)
      raw = public_send(:"#{attribute}_before_type_cast")
      return if raw.nil?
      return if raw.instance_of?(::String) && !raw.empty? && raw == raw.strip

      errors.add(attribute, "must be a non-blank String equal to its own strip")
    end

    def systems_differ
      source = source_system_before_type_cast
      target = target_system_before_type_cast
      return unless source.instance_of?(::String) && target.instance_of?(::String)
      return unless source == target

      errors.add(:target_system, "must differ from source_system")
    end
  end
end
