# frozen_string_literal: true

module Corvid
  # corvid#609 (slice 1, #1185): the money a tenant has for PRC in one fiscal
  # year, optionally for one facility, in integer cents. Corvid owns this
  # record; it is not an RPMS mirror. Append-only: a correction is a new
  # allowance, never an edit, so the figure an obligation is checked against
  # stays on record.
  class PrcBudgetAllowance < ::ActiveRecord::Base
    self.table_name = "corvid_prc_budget_allowances"

    include TenantScoped
    include CurrencyImmutable
    include PrcBudgetLedgerEntry

    FISCAL_YEARS = (2000..2100)
    SOURCE_NOTE_MAX = 500

    validates :fiscal_year, numericality: { only_integer: true, in: FISCAL_YEARS }
    # nil means the allowance is tenant-wide. A blank string is neither a
    # facility nor "no facility", so it is refused rather than guessed at.
    validates :facility_identifier, presence: true, allow_nil: true
    validates :source_note, length: { maximum: SOURCE_NOTE_MAX }
  end
end
