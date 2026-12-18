# frozen_string_literal: true

# corvid#925: one row per (tenant, coverage) recording who sponsors the
# coverage's premium. Corvid has no local Coverage table, so the coverage
# is an opaque identifier. The premium is integer cents (ADR 0004). A
# null premium_amount_cents means the amount is unknown, never zero. A
# null premium_paid_through means the paid-through day is unknown, never
# paid and never lapsed.
#
# sponsor_type is one of four codes. A self sponsorship names no
# sponsoring organization; a tribal sponsorship must name one; employer
# and federal sponsorships may leave it unknown. Identifiers that are
# present are never blank. The premium is 0 to 5,000,000 cents, and
# premium_paid_through cannot precede 2000-01-01.
class CreateCorvidCoverageSponsorships < ActiveRecord::Migration[8.1]
  SPONSOR_TYPES = %w[tribal self employer federal].freeze
  MAX_PREMIUM_AMOUNT_CENTS = 5_000_000

  PREMIUM_AMOUNT_CENTS_CHECK = <<~SQL.squish
    premium_amount_cents IS NULL OR
    (premium_amount_cents >= 0 AND premium_amount_cents <= #{MAX_PREMIUM_AMOUNT_CENTS})
  SQL
  PREMIUM_PAID_THROUGH_CHECK = "premium_paid_through IS NULL OR premium_paid_through >= DATE '2000-01-01'"
  FACILITY_IDENTIFIER_CHECK = "facility_identifier IS NULL OR btrim(facility_identifier) <> ''"
  SPONSORING_ORGANIZATION_IDENTIFIER_CHECK = <<~SQL.squish
    sponsoring_organization_identifier IS NULL OR btrim(sponsoring_organization_identifier) <> ''
  SQL
  SELF_HAS_NO_ORGANIZATION_CHECK = <<~SQL.squish
    sponsor_type <> 'self' OR sponsoring_organization_identifier IS NULL
  SQL
  TRIBAL_HAS_ORGANIZATION_CHECK = <<~SQL.squish
    sponsor_type <> 'tribal' OR sponsoring_organization_identifier IS NOT NULL
  SQL
  CURRENCY_ISO_CHECK = "currency_iso ~ '^[A-Z]{3}$'"

  def change
    create_table :corvid_coverage_sponsorships do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.string :patient_identifier, null: false
      t.string :coverage_identifier, null: false
      t.string :sponsor_type, null: false
      t.string :sponsoring_organization_identifier
      t.integer :premium_amount_cents
      t.string :currency_iso, null: false, limit: 3, default: "USD"
      t.date :premium_paid_through

      t.timestamps
    end

    add_index :corvid_coverage_sponsorships,
              [ :tenant_identifier, :coverage_identifier ],
              unique: true,
              name: "idx_corvid_coverage_sponsorships_tenant_coverage"
    add_index :corvid_coverage_sponsorships,
              [ :tenant_identifier, :patient_identifier ],
              name: "idx_corvid_coverage_sponsorships_tenant_patient"

    add_check_constraint :corvid_coverage_sponsorships,
      "sponsor_type IN (#{SPONSOR_TYPES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_coverage_sponsorships_sponsor_type_check"
    add_check_constraint :corvid_coverage_sponsorships,
      PREMIUM_AMOUNT_CENTS_CHECK,
      name: "corvid_coverage_sponsorships_premium_amount_cents_check"
    add_check_constraint :corvid_coverage_sponsorships,
      PREMIUM_PAID_THROUGH_CHECK,
      name: "corvid_coverage_sponsorships_premium_paid_through_check"
    add_check_constraint :corvid_coverage_sponsorships,
      "btrim(patient_identifier) <> ''",
      name: "corvid_coverage_sponsorships_patient_identifier_present_check"
    add_check_constraint :corvid_coverage_sponsorships,
      "btrim(coverage_identifier) <> ''",
      name: "corvid_coverage_sponsorships_coverage_identifier_present_check"
    add_check_constraint :corvid_coverage_sponsorships,
      FACILITY_IDENTIFIER_CHECK,
      name: "corvid_coverage_sponsorships_facility_identifier_present_check"
    add_check_constraint :corvid_coverage_sponsorships,
      SPONSORING_ORGANIZATION_IDENTIFIER_CHECK,
      name: "corvid_coverage_sponsorships_organization_present_check"
    add_check_constraint :corvid_coverage_sponsorships,
      SELF_HAS_NO_ORGANIZATION_CHECK,
      name: "corvid_coverage_sponsorships_self_no_organization_check"
    add_check_constraint :corvid_coverage_sponsorships,
      TRIBAL_HAS_ORGANIZATION_CHECK,
      name: "corvid_coverage_sponsorships_tribal_organization_check"
    add_check_constraint :corvid_coverage_sponsorships,
      CURRENCY_ISO_CHECK,
      name: "corvid_coverage_sponsorships_currency_iso_check"
  end
end
