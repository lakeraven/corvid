# frozen_string_literal: true

# The table holds a secret REFERENCE only, never a secret value (ADR 0006
# Decision 3).
class CreateCorvidTenantConnectionConfigs < ActiveRecord::Migration[8.1]
  ADAPTER_TYPES = %w[rpms_direct rpms_connector fhir mock].freeze

  def change
    create_table :corvid_tenant_connection_configs do |t|
      t.string :tenant_identifier, null: false
      t.string :adapter_type, null: false
      t.string :endpoint
      t.string :secret_ref
      t.string :connector_identifier

      t.timestamps
    end

    add_index :corvid_tenant_connection_configs, :tenant_identifier, unique: true

    add_check_constraint :corvid_tenant_connection_configs,
      "adapter_type IN (#{ADAPTER_TYPES.map { |type| "'#{type}'" }.join(", ")})",
      name: "corvid_tenant_configs_adapter_type_check"
    add_check_constraint :corvid_tenant_connection_configs,
      "btrim(tenant_identifier) <> ''",
      name: "corvid_tenant_configs_tenant_present_check"
  end
end
