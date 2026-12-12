# frozen_string_literal: true

module Corvid
  # corvid#609 (slice 1): an obligation (encumbrance) of part of one
  # Corvid-owned PRC budget allowance for a referral, in integer cents.
  # Distinct from Corvid::PrcObligation, which mirrors RPMS export rows.
  #
  # Append-only. The allowance must resolve in the current tenant and share
  # this row's currency; the database enforces the same through a composite
  # foreign key on (tenant_identifier, prc_budget_allowance_id, currency_iso).
  #
  # The allowance ceiling holds on every create path, not only through
  # Corvid::PrcBudgetLedger: a before_create (inside save's transaction, and
  # under save(validate: false) too) locks the allowance row FOR UPDATE,
  # requires READ COMMITTED, sums uncached and refuses an amount past the
  # remainder by raising ActiveRecord::RecordInvalid. The lock is what makes
  # the check safe; without it two creates could each see the same remainder.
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

    # Declared after PrcBudgetLedgerEntry, so the tenant, amount and currency
    # guards have already run.
    before_create :guard_allowance_ceiling!

    private

    # Read through the allowance's tenant default scope, never from an
    # in-memory target, so another tenant's allowance id and an unknown id get
    # the same error and neither reveals whether the other exists.
    def allowance_resolves_in_tenant
      return if prc_budget_allowance_id.nil?

      allowance_currency = PrcBudgetLedgerEntry.uncached do
        PrcBudgetAllowance.where(id: prc_budget_allowance_id).pick(:currency_iso)
      end
      if allowance_currency.nil?
        errors.add(:prc_budget_allowance, "must be an allowance in the current tenant")
      elsif currency_iso.present? && allowance_currency != currency_iso
        errors.add(:currency_iso, "must match the allowance's currency")
      end
    end

    def guard_allowance_ceiling!
      PrcBudgetLedgerEntry.require_read_committed!("#{self.class.name} create")
      allowance = PrcBudgetLedgerEntry.uncached { PrcBudgetAllowance.lock.find_by(id: prc_budget_allowance_id) }
      refuse_create!(:prc_budget_allowance, "must be an allowance in the current tenant") if allowance.nil?
      refuse_create!(:currency_iso, "must match the allowance's currency") if allowance.currency_iso != currency_iso

      remaining = PrcBudgetLedgerEntry.remainder_of(allowance)
      return if remaining >= 0 && amount_cents <= remaining

      refuse_create!(:amount_cents, "exceeds the cents remaining on the allowance")
    end
  end
end
