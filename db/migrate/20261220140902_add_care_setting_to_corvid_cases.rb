# frozen_string_literal: true

# Issue #902: a Case may sit in a community setting rather than a facility.
# care_setting says which kind of setting the Case declares; community_identifier
# is the opaque host-owned identifier of the community (ADR 0002).
#
# A NULL care_setting is a legacy row that declared no setting; it must also
# have no community_identifier, and existing rows satisfy that unchanged (no
# backfill). A "facility" Case needs a facility_identifier with a
# non-whitespace character and no community. A "community" Case needs a
# community_identifier with a non-whitespace character, no leading or
# trailing whitespace, and no facility. Whitespace is POSIX [[:space:]].
# A setting is never inferred from the identifiers.
class AddCareSettingToCorvidCases < ActiveRecord::Migration[8.1]
  CARE_SETTINGS = %w[facility community].freeze
  SETTING_CHECK = "corvid_cases_care_setting_check"
  SHAPE_CHECK = "corvid_cases_care_setting_shape_check"
  INDEX_NAME = "idx_corvid_cases_tenant_care_setting_community"

  def change
    add_column :corvid_cases, :care_setting, :string
    add_column :corvid_cases, :community_identifier, :string
    add_index :corvid_cases, %i[tenant_identifier care_setting community_identifier], name: INDEX_NAME
    add_check_constraint :corvid_cases, setting_sql, name: SETTING_CHECK
    add_check_constraint :corvid_cases, shape_sql, name: SHAPE_CHECK
  end

  private

  def setting_sql
    "care_setting IS NULL OR care_setting IN (#{CARE_SETTINGS.map { |value| "'#{value}'" }.join(",")})"
  end

  # Every branch is total (each comparison is guarded by IS NULL / IS NOT
  # NULL) and the whole check is wrapped in COALESCE, so it can never
  # evaluate to NULL and pass by default. Whitespace is the POSIX class
  # [[:space:]], the same definition Corvid::Case uses.
  def shape_sql
    <<~SQL.squish
      COALESCE(
        (care_setting IS NULL AND community_identifier IS NULL)
        OR (care_setting IS NOT NULL AND care_setting = 'facility'
            AND facility_identifier IS NOT NULL
            AND facility_identifier ~ '[^[:space:]]'
            AND community_identifier IS NULL)
        OR (care_setting IS NOT NULL AND care_setting = 'community'
            AND facility_identifier IS NULL
            AND community_identifier IS NOT NULL
            AND community_identifier ~ '[^[:space:]]'
            AND community_identifier !~ '^[[:space:]]|[[:space:]]$'),
        false
      )
    SQL
  end
end
