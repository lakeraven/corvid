# frozen_string_literal: true

# corvid#434 (slice 1): one row per ConceptMap for a tenant.
#
# url is the map's canonical URL. version nil means the map is
# unversioned; two unversioned rows with the same tenant and url are
# the same map and are refused. A version, when present, is stored
# exactly: blank and padded values are rejected, not trimmed. name
# nil means no name was recorded.
#
# status is a FHIR publication-status code. Only "active" maps are
# consulted by ConceptMap/$translate. source_system and target_system
# are canonical code-system URIs and must differ. Each of url,
# version, source_system, and target_system is stored exactly: blank
# and padded values, including leading or trailing tabs, newlines,
# and carriage returns, are rejected, not trimmed.
#
# No row in corvid_concept_map_elements for a code means no mapping
# was recorded. It is never a determination that two codes are
# equivalent. This migration loads no code systems and no mappings.
class CreateCorvidConceptMaps < ActiveRecord::Migration[8.1]
  STATUSES = %w[draft active retired unknown].freeze

  def change
    create_table :corvid_concept_maps do |t|
      t.string :tenant_identifier, null: false
      t.string :url, null: false
      t.string :version
      t.string :name
      t.string :status, null: false
      t.string :source_system, null: false
      t.string :target_system, null: false

      t.timestamps
    end

    add_map_indexes
    add_map_checks
  end

  private

  def add_map_indexes
    add_index :corvid_concept_maps,
              [ :tenant_identifier, :url, :version ],
              unique: true,
              nulls_not_distinct: true,
              name: "idx_corvid_concept_maps_tenant_url_version"
    # Target of the composite foreign key on
    # corvid_concept_map_elements, so an element can only reference a
    # map of its own tenant.
    add_index :corvid_concept_maps,
              [ :id, :tenant_identifier ],
              unique: true,
              name: "idx_corvid_concept_maps_id_tenant"
    add_index :corvid_concept_maps,
              [ :tenant_identifier, :source_system, :status ],
              name: "idx_corvid_concept_maps_tenant_source_status"
    add_index :corvid_concept_maps,
              [ :tenant_identifier, :target_system, :status ],
              name: "idx_corvid_concept_maps_tenant_target_status"
  end

  def add_map_checks
    add_check_constraint :corvid_concept_maps,
      in_list("status", STATUSES),
      name: "corvid_concept_maps_status_check"
    %w[url source_system target_system].each do |column|
      add_check_constraint :corvid_concept_maps,
        exact_text(column),
        name: "corvid_concept_maps_#{column}_exact_check"
    end
    add_check_constraint :corvid_concept_maps,
      nullable_exact_text("version"),
      name: "corvid_concept_maps_version_exact_check"
    add_check_constraint :corvid_concept_maps,
      "source_system <> target_system",
      name: "corvid_concept_maps_systems_differ_check"
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end

  # Non-blank, with no leading or trailing whitespace. Padding is
  # rejected, not stripped. [[:space:]] covers the characters Ruby
  # String#strip removes that PostgreSQL can store, including tab,
  # newline, and carriage return. btrim's default set is only space.
  def exact_text(column)
    "#{column} !~ '^[[:space:]]|[[:space:]]$' AND #{column} <> ''"
  end

  def nullable_exact_text(column)
    "#{column} IS NULL OR (#{exact_text(column)})"
  end
end
