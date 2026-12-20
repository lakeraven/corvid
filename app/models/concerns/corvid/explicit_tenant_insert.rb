# frozen_string_literal: true

module Corvid
  # Bulk insert for a TenantScoped model whose rows each name their own
  # tenant (corvid#963). TenantScoped's default scope is a read guard and
  # raises without an ambient tenant; through it, a bulk write would also
  # overwrite each row's tenant_identifier with the ambient one. Here
  # insert, insert!, insert_all and insert_all! write the rows as given,
  # without the default scope:
  #
  # - every row must carry its tenant_identifier; the column is NOT NULL,
  #   so a row without one is refused by the database, never filled in
  #   (the table's own constraints refuse a blank one and, for service
  #   lines, one that differs from the referral's);
  # - with an ambient tenant set, a row for a different tenant raises
  #   CrossTenantAccessError before anything is written;
  # - the table's check constraints still refuse malformed rows.
  #
  # upsert and upsert_all raise ActiveRecord::ReadOnlyRecord. An upsert can
  # overwrite an existing row through an id or unique-key conflict, and
  # that row may belong to another tenant: the check above sees only the
  # incoming rows. Nothing writes these tables by upsert.
  #
  # The same rules hold on every relation of the model, not only on the
  # class: `all`, `unscoped`, `where(...)` and an association
  # (`referral.service_lines`) reach the writers through ActiveRecord's
  # per-model relation classes, so RelationWriters is prepended to every
  # one of those, including a disable_joins association's relation.
  # A relation's scope attributes (a `where` on tenant_identifier, an
  # association's foreign key, `create_with`) are never merged into the
  # rows: a relation that carries any writes through `unscoped` instead,
  # so each row keeps the values it was given and nothing missing is
  # filled in. The ambient tenant check runs before either path. Without an ambient tenant, `all`, `where` and associations
  # still raise MissingTenantContextError from the default scope before a
  # writer is reached.
  module ExplicitTenantInsert
    extend ActiveSupport::Concern

    # Every class-level insert Rails delegates to the default-scoped
    # relation (ActiveRecord::Querying): the single-row forms too, since
    # each reaches the same relation and would otherwise raise without an
    # ambient tenant or overwrite the row's tenant with it.
    BULK_WRITERS = %i[insert insert! insert_all insert_all!].freeze
    # Writers that can overwrite an existing row, possibly another tenant's.
    REFUSED_WRITERS = %i[upsert upsert_all].freeze
    # The relation classes a model's writers are reached through: every
    # class ActiveRecord::Delegation.delegated_classes names (Relation,
    # CollectionProxy, AssociationRelation and DisableJoinsAssociationRelation,
    # what a has_many :through with disable_joins: true returns). Each model
    # has its own subclass of every one (relation_delegate_class). Read from
    # Rails rather than listed here, so a class Rails adds is guarded too.
    def self.relation_classes
      ActiveRecord::Delegation.delegated_classes
    end

    # Raises CrossTenantAccessError when an ambient tenant is set and any
    # row names a different tenant. A row without a tenant passes here and
    # is refused by the NOT NULL column.
    def self.refuse_ambient_tenant_conflict!(attributes)
      ambient = Corvid::TenantContext.current_tenant_identifier
      return if ambient.blank?

      conflict = rows_of(attributes).any? do |row|
        row = row.stringify_keys
        row.key?("tenant_identifier") && row["tenant_identifier"] != ambient
      end
      raise CrossTenantAccessError, "row tenant does not match ambient tenant" if conflict
    end

    def self.rows_of(attributes)
      attributes.is_a?(Hash) ? [ attributes ] : Array(attributes)
    end

    # Prepended to the model's relation classes.
    module RelationWriters
      BULK_WRITERS.each do |writer|
        define_method(writer) do |attributes, **options|
          ExplicitTenantInsert.refuse_ambient_tenant_conflict!(attributes)
          # InsertAll merges scope_for_create into every row; write through
          # a relation that has none.
          return super(attributes, **options) if scope_for_create.empty?

          model.unscoped.public_send(writer, attributes, **options)
        end
      end

      REFUSED_WRITERS.each do |writer|
        define_method(writer) do |*, **|
          raise ActiveRecord::ReadOnlyRecord, "#{model.name} refuses #{writer}; insert rows instead"
        end
      end
    end

    included do
      guard_relation_writers!
    end

    class_methods do
      BULK_WRITERS.each do |writer|
        define_method(writer) do |attributes, **options|
          refuse_ambient_tenant_conflict!(ExplicitTenantInsert.rows_of(attributes))
          unscoped.public_send(writer, attributes, **options)
        end
      end

      REFUSED_WRITERS.each do |writer|
        define_method(writer) do |*, **|
          raise ActiveRecord::ReadOnlyRecord, "#{name} refuses #{writer}; insert rows instead"
        end
      end

      # A subclass gets fresh relation classes; guard those too.
      def initialize_relation_delegate_cache
        super
        guard_relation_writers!
      end

      private

      def guard_relation_writers!
        ExplicitTenantInsert.relation_classes.each do |klass|
          delegate = relation_delegate_class(klass)
          delegate.prepend(RelationWriters) unless delegate <= RelationWriters
        end
      end

      def refuse_ambient_tenant_conflict!(attributes)
        ExplicitTenantInsert.refuse_ambient_tenant_conflict!(attributes)
      end
    end
  end
end
