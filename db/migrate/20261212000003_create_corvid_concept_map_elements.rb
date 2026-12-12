# frozen_string_literal: true

# corvid#434 (slice 1): one source/target row on a ConceptMap.
#
# equivalence is a FHIR R4 ConceptMapEquivalence code. target_code is
# null if and only if equivalence is "unmatched". A null target_code
# is an explicit non-match, not an equivalent code. source_display,
# target_display, and comment are null when nothing was recorded.
#
# No row for a source code means no mapping was recorded. It is never
# a determination that the code is equivalent to anything. source_code,
# and target_code when present, are stored exactly: blank and padded
# values, including leading or trailing tabs, newlines, and carriage
# returns, are rejected, not trimmed.
#
# An element's tenant is its map's tenant. The foreign key is composite,
# (concept_map_id, tenant_identifier) to corvid_concept_maps (id,
# tenant_identifier), so the database rejects an element whose tenant
# differs from its map's tenant, and a map's tenant cannot change while
# it has elements.
#
# This migration loads no code systems and no mappings.
class CreateCorvidConceptMapElements < ActiveRecord::Migration[8.1]
  # FHIR R4 ConceptMapEquivalence, in the order the terminology tests pin.
  EQUIVALENCES = %w[
    relatedto equivalent equal wider subsumes narrower specializes inexact unmatched disjoint
  ].freeze

  TARGET_CODE_NULLITY = "(equivalence = 'unmatched') = (target_code IS NULL)"

  def change
    create_table :corvid_concept_map_elements do |t|
      t.string :tenant_identifier, null: false
      t.references :concept_map, null: false, foreign_key: false, index: false
      t.string :source_code, null: false
      t.string :source_display
      t.string :target_code
      t.string :target_display
      t.string :equivalence, null: false
      t.text :comment

      t.timestamps
    end

    add_element_indexes
    add_element_checks
    add_foreign_key :corvid_concept_map_elements, :corvid_concept_maps,
                    column: [ :concept_map_id, :tenant_identifier ],
                    primary_key: [ :id, :tenant_identifier ],
                    name: "fk_corvid_concept_map_elements_map_tenant"
  end

  private

  def add_element_indexes
    # Null target codes collide, so two unmatched rows for the same
    # source code on one map cannot both be stored.
    add_index :corvid_concept_map_elements,
              [ :concept_map_id, :source_code, :target_code ],
              unique: true,
              nulls_not_distinct: true,
              name: "idx_corvid_concept_map_elements_map_codes"
    add_index :corvid_concept_map_elements,
              [ :tenant_identifier, :target_code ],
              name: "idx_corvid_concept_map_elements_tenant_target"
  end

  def add_element_checks
    add_check_constraint :corvid_concept_map_elements,
      in_list("equivalence", EQUIVALENCES),
      name: "corvid_concept_map_elements_equivalence_check"
    add_check_constraint :corvid_concept_map_elements,
      exact_text("source_code"),
      name: "corvid_concept_map_elements_source_code_exact_check"
    add_check_constraint :corvid_concept_map_elements,
      TARGET_CODE_NULLITY,
      name: "corvid_concept_map_elements_target_code_nullity_check"
    add_check_constraint :corvid_concept_map_elements,
      nullable_exact_text("target_code"),
      name: "corvid_concept_map_elements_target_code_exact_check"
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end

  # Non-blank, with no leading or trailing whitespace. Padding is
  # rejected, not stripped. [[:space:]] covers the characters Ruby
  # String#strip removes that PostgreSQL can store, including tab,
  # newline, and carriage return.
  def exact_text(column)
    "#{column} !~ '^[[:space:]]|[[:space:]]$' AND #{column} <> ''"
  end

  def nullable_exact_text(column)
    "#{column} IS NULL OR (#{exact_text(column)})"
  end
end
