# frozen_string_literal: true

# corvid#334: tenant-scoped resource inventory (housing units, treatment
# beds, in-home support slots) with a capacity and an occupied count.
# The check constraints are the guarantee that occupied never goes below
# zero or above capacity, whatever the application does under concurrency.
# resource_type is deliberately not constrained here: the valid types come
# from Corvid::ResourceTypeRegistry at runtime.
class CreateCorvidResources < ActiveRecord::Migration[8.1]
  def change
    create_table :corvid_resources do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :resource_identifier, null: false
      t.string :resource_type, null: false
      t.integer :capacity, null: false
      t.integer :occupied, null: false, default: 0

      t.timestamps
    end

    add_index :corvid_resources, [ :tenant_identifier, :resource_identifier ],
              unique: true, name: "idx_corvid_resources_tenant_resource_identifier"
    add_index :corvid_resources, [ :tenant_identifier, :resource_type ],
              name: "idx_corvid_resources_tenant_resource_type"

    add_check_constraint :corvid_resources, "capacity >= 0",
                         name: "corvid_resources_capacity_non_negative_check"
    add_check_constraint :corvid_resources, "occupied >= 0",
                         name: "corvid_resources_occupied_non_negative_check"
    add_check_constraint :corvid_resources, "occupied <= capacity",
                         name: "corvid_resources_occupied_within_capacity_check"
    add_check_constraint :corvid_resources, "resource_identifier ~ '[^[:space:]]'",
                         name: "corvid_resources_resource_identifier_present_check"
    add_check_constraint :corvid_resources, "tenant_identifier ~ '[^[:space:]]'",
                         name: "corvid_resources_tenant_identifier_present_check"
  end
end
