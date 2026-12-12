# frozen_string_literal: true

module Corvid
  # corvid#609 (slice 1): an obligation (encumbrance) of part of one
  # Corvid-owned PRC budget allowance for a referral, in integer cents.
  # Distinct from Corvid::PrcObligation, which mirrors RPMS export rows.
  #
  # Append-only. The allowance must resolve in the current tenant and share
  # this row's currency; the database enforces the same through a composite
  # foreign key on (tenant_identifier, prc_budget_allowance_id, currency_iso).
  # Checking the remainder is the ledger's job, under a row lock; this model
  # does not, because a check without that lock can race.
  class PrcBudgetObligation < ::ActiveRecord::Base
    self.table_name = "corvid_prc_budget_obligations"

    include TenantScoped
    include CurrencyImmutable
    include PrcBudgetLedgerEntry

    # The presence and tenant checks are allowance_resolves_in_tenant's, so
    # an allowance object handed in from another tenant cannot satisfy them
    # just by being loaded.
    belongs_to :prc_budget_allowance,
               class_name: "Corvid::PrcBudgetAllowance",
               inverse_of: :prc_budget_obligations,
               optional: true

    validates :prc_budget_allowance_id, presence: true
    validates :referral_identifier, presence: true
    validate :allowance_resolves_in_tenant

    private

    # Read through the allowance's tenant default scope, never from an
    # in-memory target, so another tenant's allowance id and an unknown id get
    # the same error and neither reveals whether the other exists.
    def allowance_resolves_in_tenant
      return if prc_budget_allowance_id.nil?

      allowance_currency = PrcBudgetAllowance.where(id: prc_budget_allowance_id).pick(:currency_iso)
      if allowance_currency.nil?
        errors.add(:prc_budget_allowance, "must be an allowance in the current tenant")
      elsif currency_iso.present? && allowance_currency != currency_iso
        errors.add(:currency_iso, "must match the allowance's currency")
      end
    end
  end
end
