# frozen_string_literal: true

# corvid#963: the service and date span a PRC referral asks for or
# authorizes. Coverage confirmation matches a planned service against
# these rows, so a malformed span is refused here as well as in the model:
# a blank service code or a span that ends before it starts must never
# widen what a referral is taken to cover. Both ends of the span are
# inclusive.
class CreateCorvidPrcReferralServiceLines < ActiveRecord::Migration[8.1]
  def change
    create_table :corvid_prc_referral_service_lines do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.references :prc_referral, null: false,
                    foreign_key: { to_table: :corvid_prc_referrals }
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

    add_check_constraint :corvid_prc_referral_service_lines,
      "btrim(service_code) <> ''",
      name: "corvid_prc_service_lines_service_code_present_check"
    add_check_constraint :corvid_prc_referral_service_lines,
      "service_through >= service_from",
      name: "corvid_prc_service_lines_span_check"
  end
end
