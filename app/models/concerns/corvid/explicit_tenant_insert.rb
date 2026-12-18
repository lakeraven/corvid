# frozen_string_literal: true

module Corvid
  # Bulk insert for a TenantScoped model whose rows each name their own
  # tenant (corvid#963). TenantScoped's default scope is a read guard and
  # raises without an ambient tenant; through it, insert_all would also
  # overwrite each row's tenant_identifier with the ambient one. Here
  # insert_all writes the rows as given, without the default scope:
  #
  # - every row must carry its tenant_identifier; the column is NOT NULL,
  #   so a row without one is refused by the database, never filled in;
  # - with an ambient tenant set, a row for a different tenant raises
  #   CrossTenantAccessError before anything is written;
  # - the table's check constraints still refuse malformed rows.
  module ExplicitTenantInsert
    extend ActiveSupport::Concern

    class_methods do
      def insert_all(attributes, **options)
        refuse_ambient_tenant_conflict!(attributes)
        unscoped.insert_all(attributes, **options)
      end

      private

      def refuse_ambient_tenant_conflict!(attributes)
        ambient = Corvid::TenantContext.current_tenant_identifier
        return if ambient.blank?

        conflict = Array(attributes).any? do |row|
          row = row.stringify_keys
          row.key?("tenant_identifier") && row["tenant_identifier"] != ambient
        end
        raise CrossTenantAccessError, "row tenant does not match ambient tenant" if conflict
      end
    end
  end
end
