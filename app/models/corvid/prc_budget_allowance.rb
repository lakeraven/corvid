# frozen_string_literal: true

module Corvid
  # corvid#609 (slice 1): the money a tenant has for PRC in one fiscal year,
  # optionally for one facility, in integer cents. Corvid owns this record;
  # it is not an RPMS mirror. Append-only: a correction is a new allowance,
  # never an edit, so the figure an obligation was checked against stays on
  # record. Obligations draw on it through Corvid::PrcBudgetLedger.
  class PrcBudgetAllowance < ::ActiveRecord::Base
    self.table_name = "corvid_prc_budget_allowances"

    include TenantScoped
    include CurrencyImmutable
    include PrcBudgetLedgerEntry

    FISCAL_YEARS = (2000..2100)
    SOURCE_NOTE_MAX = 500
    # Read by PrcBudgetLedgerEntry: identifiers are Strings of at most
    # IDENTIFIER_MAX_LENGTH characters, and fiscal_year is an Integer as given.
    REQUIRED_IDENTIFIERS = %w[tenant_identifier recorded_by_identifier].freeze
    OPTIONAL_IDENTIFIERS = %w[facility_identifier].freeze
    WHOLE_NUMBER_ATTRIBUTES = %w[fiscal_year].freeze

    attribute :fiscal_year, PrcBudgetLedgerEntry::WholeNumberType.new(limit: 4)

    # Restrict, not destroy: an allowance with obligations must never take
    # them with it. The row is read-only anyway; this names the intent.
    has_many :prc_budget_obligations,
             class_name: "Corvid::PrcBudgetObligation",
             inverse_of: :prc_budget_allowance,
             dependent: :restrict_with_exception

    validates :fiscal_year, numericality: { only_integer: true, in: FISCAL_YEARS }
    # nil means the allowance is tenant-wide. A blank string is neither a
    # facility nor "no facility", so it is refused rather than guessed at.
    validates :facility_identifier, presence: true, allow_nil: true
    validates :source_note, length: { maximum: SOURCE_NOTE_MAX }
  end
end
