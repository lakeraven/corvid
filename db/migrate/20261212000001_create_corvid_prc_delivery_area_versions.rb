# frozen_string_literal: true

# corvid#414: one version of a program's PRC delivery area, county by county
# (42 CFR 136.22). The database checks shape only. Overlap is enforced in
# the model. No exclusion constraint and no new extension.
class CreateCorvidPrcDeliveryAreaVersions < ActiveRecord::Migration[8.1]
  BASIS_KINDS = %w[cfr_136_22 federal_register_redesignation statutory_expansion].freeze

  # array_to_string drops NULL elements, so the position check is required
  # or a NULL county would hide inside an otherwise well-formed list.
  # The comma join checks five-digit groups, but a comma inside an element
  # joins to the same text as two real codes ("99001,99002" as one element).
  # The empty join allows only digits, so a comma or any other non-digit
  # inside an element fails it. That pattern does not check length; the
  # comma join does. Both are required.
  COUNTY_FIPS_CHECK = <<~SQL.squish
    cardinality(county_fips_codes) > 0
    AND array_position(county_fips_codes, NULL) IS NULL
    AND array_to_string(county_fips_codes, ',') ~ '^[0-9]{5}(,[0-9]{5})*$'
    AND array_to_string(county_fips_codes, '') ~ '^[0-9]*$'
  SQL
  EXPIRES_CHECK = "expires_on IS NULL OR expires_on >= effective_on"
  CITATION_CHECK = "btrim(basis_citation) <> ''"
  PROGRAM_CHECK = "btrim(program_identifier) <> ''"
  RECORDED_BY_CHECK = "btrim(recorded_by_identifier) <> ''"

  def change
    create_versions_table
    add_version_index
    add_version_checks
  end

  private

  def create_versions_table
    create_table :corvid_prc_delivery_area_versions do |t|
      t.string :tenant_identifier, null: false
      t.string :program_identifier, null: false
      t.string :county_fips_codes, array: true, null: false
      t.string :basis_kind, null: false
      t.string :basis_citation, null: false
      t.date :effective_on, null: false
      t.date :expires_on
      t.string :recorded_by_identifier, null: false

      t.timestamps
    end
  end

  def add_version_index
    add_index :corvid_prc_delivery_area_versions,
              [ :tenant_identifier, :program_identifier, :effective_on ],
              name: "idx_corvid_prcda_versions_tenant_program_effective"
  end

  def add_version_checks
    add_list_and_range_checks
    add_text_checks
  end

  def add_list_and_range_checks
    add_check_constraint :corvid_prc_delivery_area_versions,
      in_list("basis_kind", BASIS_KINDS),
      name: "corvid_prcda_versions_basis_kind_check"
    add_check_constraint :corvid_prc_delivery_area_versions,
      COUNTY_FIPS_CHECK,
      name: "corvid_prcda_versions_county_fips_check"
    add_check_constraint :corvid_prc_delivery_area_versions,
      EXPIRES_CHECK,
      name: "corvid_prcda_versions_expires_on_check"
  end

  def add_text_checks
    add_check_constraint :corvid_prc_delivery_area_versions,
      CITATION_CHECK,
      name: "corvid_prcda_versions_basis_citation_check"
    add_check_constraint :corvid_prc_delivery_area_versions,
      PROGRAM_CHECK,
      name: "corvid_prcda_versions_program_identifier_check"
    add_check_constraint :corvid_prc_delivery_area_versions,
      RECORDED_BY_CHECK,
      name: "corvid_prcda_versions_recorded_by_check"
  end

  def in_list(column, values)
    quoted = values.map { |value| connection.quote(value) }.join(",")
    "#{column} IN (#{quoted})"
  end
end
