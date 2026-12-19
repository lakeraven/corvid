# frozen_string_literal: true

# corvid#341: CMS OPPS Final Rule Addendum Q, the add-on payment for drugs
# furnished by IHS and tribal hospitals. National CMS reference data (no
# tenant column), one snapshot per calendar year, loaded only from a
# published file recorded with its source URL and SHA-256 checksum.
#
# A missing row means "could not price", never zero: addon_payment is
# NOT NULL and strictly positive.
class CreateCorvidOppsTribalDrugAddons < ActiveRecord::Migration[8.1]
  FACILITY_CLASSES = %w[ihs tribal].freeze

  def change
    create_table :corvid_opps_tribal_drug_addons do |t|
      t.integer :calendar_year, null: false
      t.string :hcpcs_code, null: false
      t.string :facility_class, null: false
      t.decimal :addon_payment, precision: 12, scale: 2, null: false
      t.string :release_label, null: false
      t.string :source_url, null: false
      t.string :source_checksum_sha256, null: false

      t.timestamps
    end

    add_index :corvid_opps_tribal_drug_addons,
              [ :calendar_year, :hcpcs_code, :facility_class ],
              unique: true,
              name: "idx_corvid_opps_tribal_drug_addons_cy_hcpcs_class"

    add_check_constraint :corvid_opps_tribal_drug_addons,
      "addon_payment > 0",
      name: "corvid_opps_tribal_drug_addons_addon_payment_check"
    add_check_constraint :corvid_opps_tribal_drug_addons,
      "facility_class IN (#{FACILITY_CLASSES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_opps_tribal_drug_addons_facility_class_check"
    add_check_constraint :corvid_opps_tribal_drug_addons,
      "source_checksum_sha256 ~ '^[0-9a-f]{64}$'",
      name: "corvid_opps_tribal_drug_addons_checksum_check"
    add_check_constraint :corvid_opps_tribal_drug_addons,
      "source_url LIKE 'https://%'",
      name: "corvid_opps_tribal_drug_addons_source_url_check"
    add_check_constraint :corvid_opps_tribal_drug_addons,
      "hcpcs_code ~ '^[A-Z0-9]{5}$'",
      name: "corvid_opps_tribal_drug_addons_hcpcs_code_format_check"
    add_check_constraint :corvid_opps_tribal_drug_addons,
      "calendar_year BETWEEN 2000 AND 2100",
      name: "corvid_opps_tribal_drug_addons_calendar_year_check"
    add_check_constraint :corvid_opps_tribal_drug_addons,
      "btrim(release_label) <> ''",
      name: "corvid_opps_tribal_drug_addons_release_label_present_check"
  end
end
