# frozen_string_literal: true

# corvid#211: bounds of an approved PRC authorization. A null date, unit count,
# or amount means that bound was not recorded. used_units and
# used_amount_cents stay 0 until a draw is recorded, and a positive draw
# cannot be stored while the matching bound is null. Amounts are integer
# cents (ADR 0004).
class AddAuthorizationScopeToCorvidPrcReferrals < ActiveRecord::Migration[8.1]
  AUTHORIZATION_TYPES = %w[prospective concurrent retrospective].freeze

  # Each expression is one database rule. Null comparisons pass a CHECK, so
  # the non-negative predicates allow a null authorized bound, and the scope
  # predicates state the null case themselves.
  SCOPE_CHECKS = {
    "corvid_prc_referrals_authorized_units_check" =>
      "authorized_units IS NULL OR authorized_units >= 0",
    "corvid_prc_referrals_used_units_check" =>
      "used_units >= 0",
    "corvid_prc_referrals_authorized_amount_cents_check" =>
      "authorized_amount_cents IS NULL OR authorized_amount_cents >= 0",
    "corvid_prc_referrals_used_amount_cents_check" =>
      "used_amount_cents >= 0",
    "corvid_prc_referrals_used_units_scope_check" =>
      "(authorized_units IS NULL AND used_units = 0) OR " \
      "(authorized_units IS NOT NULL AND used_units <= authorized_units)",
    "corvid_prc_referrals_used_amount_scope_check" =>
      "(authorized_amount_cents IS NULL AND used_amount_cents = 0) OR " \
      "(authorized_amount_cents IS NOT NULL AND used_amount_cents <= authorized_amount_cents)",
    "corvid_prc_referrals_authorized_dates_check" =>
      "authorized_from IS NULL OR authorized_through IS NULL OR authorized_from <= authorized_through",
    "corvid_prc_referrals_authorization_type_check" =>
      "authorization_type IS NULL OR authorization_type IN (#{AUTHORIZATION_TYPES.map { |type| "'#{type}'" }.join(',')})"
  }.freeze

  def change
    add_authorization_scope_columns
    add_authorization_scope_checks
  end

  private

  def add_authorization_scope_columns
    add_column :corvid_prc_referrals, :authorized_from, :date
    add_column :corvid_prc_referrals, :authorized_through, :date
    add_column :corvid_prc_referrals, :authorized_units, :integer
    add_column :corvid_prc_referrals, :used_units, :integer, null: false, default: 0
    add_column :corvid_prc_referrals, :authorized_amount_cents, :bigint
    add_column :corvid_prc_referrals, :used_amount_cents, :bigint, null: false, default: 0
    add_column :corvid_prc_referrals, :authorization_type, :string
  end

  def add_authorization_scope_checks
    SCOPE_CHECKS.each do |name, expression|
      add_check_constraint :corvid_prc_referrals, expression, name: name
    end
  end
end
