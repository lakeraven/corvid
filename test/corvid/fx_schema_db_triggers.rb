# frozen_string_literal: true

require "set"
require_relative "fx_schema_declarations"

# Compare live PostgreSQL triggers (non-internal) to create_trigger names in schema.rb.
module FxSchemaDbTriggers
  module_function

  def non_internal_trigger_names(connection)
    connection.select_values(<<~SQL.squish)
      SELECT tgname FROM pg_trigger WHERE NOT tgisinternal ORDER BY tgname
    SQL
  end

  def triggers_missing_from_schema(connection, schema_text)
    db_names = non_internal_trigger_names(connection)
    schema_names = FxSchemaDeclarations.schema_trigger_names(schema_text).to_set
    db_names.reject { |name| schema_names.include?(name) }.sort
  end
end
