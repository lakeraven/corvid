# frozen_string_literal: true

# corvid#963: the service and date span a PRC referral asks for or
# authorizes. Coverage confirmation matches a planned service against
# these rows, so a malformed span is refused here as well as in the model:
# a blank or non-code service code or a span that ends before it starts must never
# widen what a referral is taken to cover. Both ends of the span are
# inclusive.
class CreateCorvidPrcReferralServiceLines < ActiveRecord::Migration[8.1]
  SERVICE_CODE_PATTERN = "^[A-Z0-9][A-Z0-9.-]{0,15}$"
  # Same range as PrcReferralServiceLine::USABLE_DATES.
  FIRST_USABLE_DATE = "1900-01-01"
  LAST_USABLE_DATE = "2199-12-31"

  def change
    create_table :corvid_prc_referral_service_lines do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false
      t.string :service_code, null: false
      t.date :service_from, null: false
      t.date :service_through, null: false

      t.timestamps
    end

    add_index :corvid_prc_referral_service_lines,
              [ :tenant_identifier, :prc_referral_id ],
              name: "idx_corvid_prc_service_lines_tenant_referral"
    add_index :corvid_prc_referral_service_lines,
              [ :tenant_identifier, :service_code ],
              name: "idx_corvid_prc_service_lines_tenant_service_code"

    # A line belongs to its referral's tenant. The composite foreign key
    # refuses a line, however written (insert_all skips validations), whose
    # tenant differs from its referral's; it needs the referrals' unique
    # (tenant_identifier, id) key.
    add_index :corvid_prc_referrals, [ :tenant_identifier, :id ],
              unique: true, name: "idx_corvid_prc_referrals_tenant_id"
    add_foreign_key :corvid_prc_referral_service_lines, :corvid_prc_referrals,
                    column: [ :tenant_identifier, :prc_referral_id ],
                    primary_key: [ :tenant_identifier, :id ],
                    name: "fk_corvid_prc_service_lines_same_tenant_referral"
    # NOT NULL alone accepts a blank tenant; no tenant is blank.
    add_check_constraint :corvid_prc_referral_service_lines,
      "btrim(tenant_identifier) <> ''",
      name: "corvid_prc_service_lines_tenant_present_check"

    # A code, not text: an upper-case letter or digit, then up to 15 more
    # of those, dots or hyphens. Same shape as
    # PrcReferralServiceLine::SERVICE_CODE_FORMAT, which normalizes case
    # and surrounding spaces before saving; this also refuses blank.
    add_check_constraint :corvid_prc_referral_service_lines,
      "service_code ~ '#{SERVICE_CODE_PATTERN}'",
      name: "corvid_prc_service_lines_service_code_shape_check"
    add_check_constraint :corvid_prc_referral_service_lines,
      "service_through >= service_from",
      name: "corvid_prc_service_lines_span_check"
    add_check_constraint :corvid_prc_referral_service_lines,
      "service_from >= '#{FIRST_USABLE_DATE}' AND service_from <= '#{LAST_USABLE_DATE}' " \
      "AND service_through >= '#{FIRST_USABLE_DATE}' AND service_through <= '#{LAST_USABLE_DATE}'",
      name: "corvid_prc_service_lines_date_range_check"
  end
end
