# frozen_string_literal: true

module Corvid
  # corvid#609 (slice 1): obligates PRC money against a Corvid-owned
  # allowance. `tenant:` is required: a blank value raises
  # MissingTenantContextError, and anything but a storable String (a Symbol,
  # an Integer, a string with a NUL byte or invalid UTF-8) raises
  # ArgumentError. TenantContext is never read to fill one in.
  # Each public method refuses a conflicting ambient tenant, then runs inside
  # TenantContext.with_tenant so model default scopes use this tenant.
  #
  # `obligate` returns a Result whose status is one of:
  # - :obligated              the obligation was written
  # - :insufficient_allowance determined no: the remainder is too small
  # - :could_not_determine    no allowance in this tenant answers to the id
  # - :invalid_request        the request itself is malformed
  # A missing allowance is never read as zero or as the full amount. A
  # string argument Postgres cannot store (a NUL byte, invalid UTF-8, a
  # non-UTF-8 encoding with non-ASCII bytes) is :invalid_request, refused
  # before any query, and so is a tenant, referral_identifier or
  # recorded_by_identifier longer than 255 characters (remaining_cents
  # returns nil for such a tenant).
  #
  # Raised, not returned: ActiveRecord::TransactionIsolationError (not READ
  # COMMITTED), PrcBudgetLedgerEntry::SplitConnectionError (the two models
  # on different connection pools), CrossTenantAccessError (a conflicting
  # ambient tenant), and database lock errors such as
  # ActiveRecord::LockWaitTimeout or ActiveRecord::Deadlocked. None of these
  # is an answer about the allowance, so none is turned into a status.
  #
  # Concurrency: the allowance row is locked (SELECT ... FOR UPDATE) before
  # its obligations are summed, so two obligations against one allowance
  # serialize on that lock and the second sees the first's committed row.
  # That relies on each statement taking a fresh snapshot, which READ
  # COMMITTED gives and REPEATABLE READ does not, so any other isolation
  # level is refused rather than risk obligating money twice.
  #
  # Every read the decision depends on (the isolation level, the locked
  # allowance, the sum) runs with the query cache off, which Rails turns on
  # for every request and job; a cached sum would miss an obligation another
  # connection committed. The allowance and obligation reads are built from
  # an unscoped relation filtered on this service's tenant, so a caller's
  # ambient relation scope (scoping, unscoped { }, none.scoping) changes
  # nothing, and another tenant's allowance is "could not determine". The
  # transaction and those reads use the ledger models' own connection, which
  # must be one pool for both models (else SplitConnectionError).
  # PrcBudgetObligation enforces the same ceiling on create, so a direct
  # create cannot go around this service.
  class PrcBudgetLedger
    include ExplicitTenantScope

    Result = Struct.new(:status, :obligation, :remaining_cents, :reason, keyword_init: true) do
      def obligated?
        status == :obligated
      end
    end

    MAX_AMOUNT_CENTS = PrcBudgetLedgerEntry::MAX_AMOUNT_CENTS

    attr_reader :tenant, :facility

    def initialize(tenant:)
      unless tenant.nil? || tenant.is_a?(String)
        raise ArgumentError, "tenant must be a String, got #{tenant.class}"
      end
      unless tenant.nil? || PrcBudgetLedgerEntry.storable_string?(tenant)
        raise ArgumentError, "tenant must be valid UTF-8 text with no NUL byte"
      end

      assign_explicit_scope!(tenant: tenant, facility: nil)
    end

    # Integer cents left on the allowance, or nil when no allowance in this
    # tenant answers to the id. nil is "could not determine", never zero. A
    # negative remainder means rows got past every guard; it is not a figure
    # anyone can act on, so it is nil too.
    def remaining_cents(allowance_id)
      guard_ambient_tenant!
      PrcBudgetLedgerEntry.require_shared_connection!
      return nil unless allowance_id.instance_of?(Integer)
      # No row can carry a tenant longer than the column allows.
      return nil unless PrcBudgetLedgerEntry.identifier_length_ok?(tenant)

      with_service_tenant do
        allowance = PrcBudgetLedgerEntry.uncached { allowances.find_by(id: allowance_id) }
        remaining = allowance && PrcBudgetLedgerEntry.remainder_of(allowance)
        remaining if remaining&.>=(0)
      end
    end

    def obligate(allowance_id:, amount_cents:, currency_iso:, referral_identifier:, recorded_by_identifier:)
      guard_ambient_tenant!
      PrcBudgetLedgerEntry.require_shared_connection!
      problem = request_problem(allowance_id, amount_cents, currency_iso, referral_identifier, recorded_by_identifier)
      return invalid_request(problem) if problem
      return could_not_determine("no allowance was named") if allowance_id.nil?

      request = {
        allowance_id: allowance_id,
        amount_cents: amount_cents,
        currency_iso: currency_iso,
        referral_identifier: referral_identifier,
        recorded_by_identifier: recorded_by_identifier
      }
      with_service_tenant { obligate_in_transaction(request) }
    end

    private

    # Checked before any query. Integer only: a Float, BigDecimal, Rational
    # or String is refused even when whole, because cents are never rounded.
    # Identifiers longer than IDENTIFIER_MAX_LENGTH are refused here too,
    # since the insert would otherwise fail in the database and abort the
    # caller's transaction.
    def request_problem(allowance_id, amount_cents, currency_iso, referral_identifier, recorded_by_identifier)
      return "allowance_id must be an Integer" unless allowance_id.nil? || allowance_id.instance_of?(Integer)
      return "amount_cents must be a positive Integer number of cents" unless positive_whole_cents?(amount_cents)
      return "currency_iso is required" unless present_string?(currency_iso)
      return "referral_identifier is required" unless present_string?(referral_identifier)
      return "recorded_by_identifier is required" unless present_string?(recorded_by_identifier)

      { tenant: tenant, referral_identifier: referral_identifier, recorded_by_identifier: recorded_by_identifier }
        .each do |name, value|
          next if PrcBudgetLedgerEntry.identifier_length_ok?(value)

          return "#{name} is longer than #{PrcBudgetLedgerEntry::IDENTIFIER_MAX_LENGTH} characters"
        end
      nil
    end

    def positive_whole_cents?(value)
      value.instance_of?(Integer) && value.between?(1, MAX_AMOUNT_CENTS)
    end

    # Storable is checked first: strip raises on invalid UTF-8.
    def present_string?(value)
      PrcBudgetLedgerEntry.storable_string?(value) && value.strip.present?
    end

    def allowances
      PrcBudgetLedgerEntry.allowances_in(tenant)
    end

    def obligate_in_transaction(request)
      PrcBudgetAllowance.transaction do
        PrcBudgetLedgerEntry.uncached do
          PrcBudgetLedgerEntry.require_read_committed!("PrcBudgetLedger#obligate")
          obligate_locked(request)
        end
      end
    rescue ActiveRecord::RecordInvalid => e
      invalid_request(e.record.errors.full_messages.to_sentence)
    end

    def obligate_locked(request)
      allowance = allowances.lock.find_by(id: request[:allowance_id])
      return could_not_determine("no allowance in this tenant has that id") if allowance.nil?
      if allowance.currency_iso != request[:currency_iso]
        return invalid_request("currency_iso does not match the allowance's currency")
      end

      remaining = PrcBudgetLedgerEntry.remainder_of(allowance)
      return could_not_determine("the allowance's obligations already exceed it") if remaining.negative?

      if request[:amount_cents] > remaining
        return Result.new(
          status: :insufficient_allowance,
          remaining_cents: remaining,
          reason: "amount_cents exceeds the #{remaining} cents remaining on the allowance"
        )
      end

      obligation = create_obligation!(allowance, request)
      # Computed, not re-read: the lock is still held, so nothing else can
      # have obligated against this allowance since the sum.
      Result.new(status: :obligated, obligation: obligation, remaining_cents: remaining - obligation.amount_cents)
    end

    def create_obligation!(allowance, request)
      PrcBudgetObligation.create!(
        tenant_identifier: tenant,
        prc_budget_allowance_id: allowance.id,
        amount_cents: request[:amount_cents],
        currency_iso: request[:currency_iso],
        referral_identifier: request[:referral_identifier],
        recorded_by_identifier: request[:recorded_by_identifier]
      )
    end

    def invalid_request(reason)
      Result.new(status: :invalid_request, reason: reason)
    end

    def could_not_determine(reason)
      Result.new(status: :could_not_determine, reason: reason)
    end
  end
end
