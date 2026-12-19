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
  # under save(validate: false) too) requires both models on one connection
  # pool (else PrcBudgetLedgerEntry::SplitConnectionError), requires READ
  # COMMITTED (else ActiveRecord::TransactionIsolationError), locks the
  # allowance row FOR UPDATE, sums uncached and refuses an amount past the
  # remainder by raising ActiveRecord::RecordInvalid. The lock is what makes
  # the check safe; without it two creates could each see the same remainder.
  # The allowance lookups and the sum are built on an unscoped relation with
  # the tenant named explicitly (the current tenant, which this row's tenant
  # must equal), so an ambient relation scope cannot change them.
  class PrcBudgetObligation < ::ActiveRecord::Base
    self.table_name = "corvid_prc_budget_obligations"

    include TenantScoped
    include CurrencyImmutable
    include PrcBudgetLedgerEntry

    # Read by PrcBudgetLedgerEntry: identifiers are Strings of at most
    # IDENTIFIER_MAX_LENGTH characters, and the allowance id is an Integer as
    # given, so "3609abc" or 3609.9 never lands on allowance 3609.
    REQUIRED_IDENTIFIERS = %w[tenant_identifier referral_identifier recorded_by_identifier].freeze
    OPTIONAL_IDENTIFIERS = [].freeze
    WHOLE_NUMBER_ATTRIBUTES = %w[prc_budget_allowance_id].freeze

    attribute :prc_budget_allowance_id, PrcBudgetLedgerEntry::WholeNumberType.new(limit: 8)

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

    # Read from the database in the current tenant (TenantContext, named
    # explicitly), never from an in-memory target or whatever default scope
    # is in force, so another tenant's allowance id and an unknown id get the
    # same error and neither reveals whether the other exists. A row whose
    # own tenant differs is left to guard_tenant_on_create!, which raises
    # CrossTenantAccessError.
    def allowance_resolves_in_tenant
      return if prc_budget_allowance_id.nil?

      allowance_currency = PrcBudgetLedgerEntry.uncached do
        PrcBudgetLedgerEntry.allowances_in(TenantContext.current_tenant_identifier)
                            .where(id: prc_budget_allowance_id).pick(:currency_iso)
      end
      if allowance_currency.nil?
        errors.add(:prc_budget_allowance, "must be an allowance in the current tenant")
      elsif currency_iso.present? && allowance_currency != currency_iso
        errors.add(:currency_iso, "must match the allowance's currency")
      end
    end

    # tenant_identifier has already been checked against the current tenant
    # by guard_tenant_on_create!.
    def guard_allowance_ceiling!
      PrcBudgetLedgerEntry.require_shared_connection!
      PrcBudgetLedgerEntry.require_read_committed!("#{self.class.name} create")
      allowance = PrcBudgetLedgerEntry.uncached do
        PrcBudgetLedgerEntry.allowances_in(tenant_identifier).lock.find_by(id: prc_budget_allowance_id)
      end
      refuse_create!(:prc_budget_allowance, "must be an allowance in the current tenant") if allowance.nil?
      refuse_create!(:currency_iso, "must match the allowance's currency") if allowance.currency_iso != currency_iso

      remaining = PrcBudgetLedgerEntry.remainder_of(allowance)
      if remaining.negative?
        refuse_create!(:amount_cents, "cannot be obligated: the remainder on the allowance could not be determined")
      end
      return if amount_cents <= remaining

      refuse_create!(:amount_cents, "exceeds the cents remaining on the allowance")
    end
  end
end
