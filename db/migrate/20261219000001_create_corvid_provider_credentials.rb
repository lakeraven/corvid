# frozen_string_literal: true

# corvid#147: one row per recorded credentialing fact for a provider with a
# payer. Codes and opaque tokens only (provider and payer identifiers, the
# NPI, the enrollment status, and the dates). Rows are append-only; a later
# fact is a new row. The current fact for a provider and payer is the
# latest as_of_on, and the highest id when two rows share that day.
#
# Fails closed. A null npi_verified_on means the NPI has not been
# verified, never that it was. The database checks only that npi is ten
# ASCII digits; the check digit is validated by the model and again when
# the status is read, so a stored bad check digit is never credentialed.
#
# as_of_on may not be later than the day the row was written. created_at
# is stored in UTC, so the check allows one day of slack past the UTC day
# for application zones ahead of UTC. The model is stricter: a row whose
# as_of_on is after its created_at day in the application zone is read as
# :future_record and is never credentialed.
class CreateCorvidProviderCredentials < ActiveRecord::Migration[8.1]
  ENROLLMENT_STATUSES = %w[enrolled pending denied terminated].freeze

  def change
    create_table :corvid_provider_credentials do |t|
      t.string :tenant_identifier, null: false
      t.string :provider_identifier, null: false
      t.string :npi, null: false
      t.string :payer_identifier, null: false
      t.string :enrollment_status, null: false
      t.date :npi_verified_on
      t.date :effective_on, null: false
      t.date :expires_on, null: false
      t.date :as_of_on, null: false

      t.timestamps
    end

    add_index :corvid_provider_credentials,
              [ :tenant_identifier, :provider_identifier, :payer_identifier, :as_of_on ],
              name: "idx_corvid_provider_credentials_tenant_provider_payer_as_of"

    add_check_constraint :corvid_provider_credentials,
      "enrollment_status IN (#{ENROLLMENT_STATUSES.map { |code| "'#{code}'" }.join(",")})",
      name: "corvid_provider_credentials_enrollment_status_check"
    add_check_constraint :corvid_provider_credentials,
      "npi ~ '^[0-9]{10}$'",
      name: "corvid_provider_credentials_npi_format_check"
    add_check_constraint :corvid_provider_credentials,
      "expires_on >= effective_on",
      name: "corvid_provider_credentials_window_check"
    add_check_constraint :corvid_provider_credentials,
      "btrim(provider_identifier) <> ''",
      name: "corvid_provider_credentials_provider_identifier_present_check"
    add_check_constraint :corvid_provider_credentials,
      "btrim(payer_identifier) <> ''",
      name: "corvid_provider_credentials_payer_identifier_present_check"
    add_check_constraint :corvid_provider_credentials,
      "as_of_on >= DATE '2000-01-01'",
      name: "corvid_provider_credentials_as_of_on_floor_check"
    add_check_constraint :corvid_provider_credentials,
      "as_of_on <= (created_at + INTERVAL '1 day')::date",
      name: "corvid_provider_credentials_as_of_on_created_at_check"
    add_check_constraint :corvid_provider_credentials,
      "npi_verified_on IS NULL OR (npi_verified_on >= DATE '2000-01-01' AND npi_verified_on <= as_of_on)",
      name: "corvid_provider_credentials_npi_verified_on_range_check"
    add_check_constraint :corvid_provider_credentials,
      "isfinite(effective_on) AND isfinite(expires_on) AND isfinite(as_of_on) " \
      "AND (npi_verified_on IS NULL OR isfinite(npi_verified_on))",
      name: "corvid_provider_credentials_dates_finite_check"
  end
end
