# frozen_string_literal: true

# corvid#609 (slice 1): a Corvid-owned PRC budget ledger. An allowance is the
# money a tenant has to spend for a fiscal year; an obligation encumbers part
# of one allowance for a referral. Both are append-only, in integer cents.
#
# Every rule here is a plain column, CHECK or foreign key, because CI builds
# the test database from schema.rb and never replays this file. No triggers
# and no functions.
class CreateCorvidPrcBudgetLedger < ActiveRecord::Migration[8.1]
  ALLOWANCES = :corvid_prc_budget_allowances
  OBLIGATIONS = :corvid_prc_budget_obligations
  SOURCE_NOTE_MAX = 500

  def change
    create_allowances_table
    add_allowance_checks
    create_obligations_table
    add_obligation_checks
    add_same_tenant_and_currency_foreign_key
  end

  private

  def create_allowances_table
    create_table ALLOWANCES do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.integer :fiscal_year, null: false
      t.bigint :amount_cents, null: false
      t.string :currency_iso, null: false
      t.string :recorded_by_identifier, null: false
      t.string :source_note

      t.timestamps
    end

    # The composite foreign key below needs a unique target. id alone is
    # already unique; adding tenant and currency lets the database refuse an
    # obligation whose tenant or currency differs from its allowance's.
    add_index ALLOWANCES, [ :tenant_identifier, :id, :currency_iso ],
              unique: true,
              name: "idx_corvid_prc_budget_allowances_tenant_id_currency"
    add_index ALLOWANCES, [ :tenant_identifier, :fiscal_year, :facility_identifier ],
              name: "idx_corvid_prc_budget_allowances_tenant_year_facility"
  end

  def add_allowance_checks
    add_shared_checks(ALLOWANCES)
    add_check_constraint ALLOWANCES,
      "fiscal_year >= 2000 AND fiscal_year <= 2100",
      name: "corvid_prc_budget_allowances_fiscal_year_check"
    add_check_constraint ALLOWANCES,
      "facility_identifier IS NULL OR btrim(facility_identifier) <> ''",
      name: "corvid_prc_budget_allowances_facility_identifier_check"
    add_check_constraint ALLOWANCES,
      "source_note IS NULL OR char_length(source_note) <= #{SOURCE_NOTE_MAX}",
      name: "corvid_prc_budget_allowances_source_note_length_check"
  end

  def create_obligations_table
    create_table OBLIGATIONS do |t|
      t.string :tenant_identifier, null: false
      t.bigint :prc_budget_allowance_id, null: false
      t.string :referral_identifier, null: false
      t.bigint :amount_cents, null: false
      t.string :currency_iso, null: false
      t.string :recorded_by_identifier, null: false

      t.timestamps
    end

    # Leads with the foreign key's columns, so it backs both the key and the
    # per-allowance sum the ledger reads under the allowance lock.
    add_index OBLIGATIONS, [ :tenant_identifier, :prc_budget_allowance_id, :currency_iso ],
              name: "idx_corvid_prc_budget_obligations_tenant_allowance_currency"
    add_index OBLIGATIONS, [ :tenant_identifier, :referral_identifier ],
              name: "idx_corvid_prc_budget_obligations_tenant_referral"
  end

  def add_obligation_checks
    add_shared_checks(OBLIGATIONS)
    add_check_constraint OBLIGATIONS,
      "btrim(referral_identifier) <> ''",
      name: "corvid_prc_budget_obligations_referral_identifier_check"
  end

  # Both tables hold positive integer cents in a three-letter currency,
  # written by a named person in a named tenant.
  def add_shared_checks(table)
    add_check_constraint table, "amount_cents > 0", name: "#{table}_amount_cents_check"
    add_check_constraint table, "char_length(currency_iso) = 3", name: "#{table}_currency_iso_check"
    add_check_constraint table, "btrim(tenant_identifier) <> ''", name: "#{table}_tenant_identifier_check"
    add_check_constraint table,
      "btrim(recorded_by_identifier) <> ''",
      name: "#{table}_recorded_by_identifier_check"
  end

  # Every column is NOT NULL, so MATCH SIMPLE never skips the check: an
  # obligation must name an allowance in its own tenant and currency.
  def add_same_tenant_and_currency_foreign_key
    add_foreign_key OBLIGATIONS, ALLOWANCES,
                    column: [ :tenant_identifier, :prc_budget_allowance_id, :currency_iso ],
                    primary_key: [ :tenant_identifier, :id, :currency_iso ],
                    name: "fk_corvid_prc_budget_obligations_same_tenant_currency"
  end
end
