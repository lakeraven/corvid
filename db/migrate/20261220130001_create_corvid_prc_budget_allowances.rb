# frozen_string_literal: true

# corvid#609 (slice 1, #1185): a Corvid-owned PRC budget allowance, the money
# a tenant has to spend for a fiscal year, append-only, in integer cents.
# Obligations against it come in a later slice.
#
# Every rule here is a plain column or CHECK, because CI builds the test
# database from schema.rb and never replays this file. No triggers and no
# functions.
class CreateCorvidPrcBudgetAllowances < ActiveRecord::Migration[8.1]
  TABLE = :corvid_prc_budget_allowances
  SOURCE_NOTE_MAX = 500
  IDENTIFIER_MAX = 255
  # True for a string of only whitespace (or empty). [[:space:]] covers tab,
  # newline, carriage return, form feed and vertical tab as well as the
  # space btrim strips.
  BLANK_PATTERN = "'^[[:space:]]*$'"

  def change
    create_table TABLE do |t|
      t.string :tenant_identifier, null: false
      t.string :facility_identifier
      t.integer :fiscal_year, null: false
      t.bigint :amount_cents, null: false
      t.string :currency_iso, null: false
      t.string :recorded_by_identifier, null: false
      t.string :source_note

      t.timestamps
    end

    add_index TABLE, [ :tenant_identifier, :fiscal_year, :facility_identifier ],
              name: "idx_corvid_prc_budget_allowances_tenant_year_facility"

    add_checks
  end

  private

  def add_checks
    add_check_constraint TABLE, "amount_cents > 0", name: "#{TABLE}_amount_cents_check"
    add_check_constraint TABLE, "char_length(currency_iso) = 3", name: "#{TABLE}_currency_iso_check"
    add_check_constraint TABLE, "fiscal_year >= 2000 AND fiscal_year <= 2100", name: "#{TABLE}_fiscal_year_check"
    add_check_constraint TABLE,
      "source_note IS NULL OR char_length(source_note) <= #{SOURCE_NOTE_MAX}",
      name: "#{TABLE}_source_note_length_check"
    add_check_constraint TABLE,
      "facility_identifier IS NULL OR facility_identifier !~ #{BLANK_PATTERN}",
      name: "#{TABLE}_facility_identifier_check"
    %i[tenant_identifier recorded_by_identifier].each do |column|
      add_check_constraint TABLE, "#{column} !~ #{BLANK_PATTERN}", name: "#{TABLE}_#{column}_check"
    end
    # Short enough for a btree index entry.
    %i[tenant_identifier recorded_by_identifier facility_identifier].each do |column|
      add_check_constraint TABLE, "char_length(#{column}) <= #{IDENTIFIER_MAX}", name: "#{TABLE}_#{column}_length"
    end
  end
end
