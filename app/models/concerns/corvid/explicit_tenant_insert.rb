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
  #   so a row without one is refused by the database, never filled in;
  # - with an ambient tenant set, a row for a different tenant raises
  #   CrossTenantAccessError before anything is written;
  # - the table's check constraints still refuse malformed rows.
  #
  # upsert and upsert_all raise ActiveRecord::ReadOnlyRecord. An upsert can
  # overwrite an existing row through an id or unique-key conflict, and
  # that row may belong to another tenant: the check above sees only the
  # incoming rows. Nothing writes these tables by upsert.
  module ExplicitTenantInsert
    extend ActiveSupport::Concern

    # Every class-level insert Rails delegates to the default-scoped
    # relation (ActiveRecord::Querying): the single-row forms too, since
    # each reaches the same relation and would otherwise raise without an
    # ambient tenant or overwrite the row's tenant with it.
    BULK_WRITERS = %i[insert insert! insert_all insert_all!].freeze
    # Writers that can overwrite an existing row, possibly another tenant's.
    REFUSED_WRITERS = %i[upsert upsert_all].freeze

    class_methods do
      BULK_WRITERS.each do |writer|
        define_method(writer) do |attributes, **options|
          rows = attributes.is_a?(Hash) ? [ attributes ] : Array(attributes)
          refuse_ambient_tenant_conflict!(rows)
          unscoped.public_send(writer, attributes, **options)
        end
      end

      REFUSED_WRITERS.each do |writer|
        define_method(writer) do |*, **|
          raise ActiveRecord::ReadOnlyRecord, "#{name} refuses #{writer}; insert rows instead"
        end
      end

      private

      def refuse_ambient_tenant_conflict!(attributes)
        ambient = Corvid::TenantContext.current_tenant_identifier
        return if ambient.blank?

        conflict = attributes.any? do |row|
          row = row.stringify_keys
          row.key?("tenant_identifier") && row["tenant_identifier"] != ambient
        end
        raise CrossTenantAccessError, "row tenant does not match ambient tenant" if conflict
      end
    end
  end
end
