# frozen_string_literal: true

module Corvid
  # corvid#609 (slice 1): obligates PRC money against a Corvid-owned
  # allowance. `tenant:` is required and a blank value raises
  # MissingTenantContextError; TenantContext is never read to fill one in.
  # Each public method refuses a conflicting ambient tenant, then runs inside
  # TenantContext.with_tenant so model default scopes use this tenant.
  #
  # `obligate` returns a Result whose status is one of:
  # - :obligated              the obligation was written
  # - :insufficient_allowance determined no: the remainder is too small
  # - :could_not_determine    no allowance in this tenant answers to the id
  # - :invalid_request        the request itself is malformed
  # A missing allowance is never read as zero or as the full amount.
  #
  # Concurrency: the allowance row is locked (SELECT ... FOR UPDATE) before
  # its obligations are summed, so two obligations against one allowance
  # serialize on that lock and the second sees the first's committed row.
  # That relies on each statement taking a fresh snapshot, which READ
  # COMMITTED gives and REPEATABLE READ does not, so any other isolation
  # level is refused rather than risk obligating money twice.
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
      assign_explicit_scope!(tenant: tenant, facility: nil)
    end

    # Integer cents left on the allowance, or nil when no allowance in this
    # tenant answers to the id. nil is "could not determine", never zero.
    def remaining_cents(allowance_id)
      guard_ambient_tenant!
      return nil unless allowance_id.instance_of?(Integer)

      with_service_tenant do
        allowance = PrcBudgetAllowance.find_by(id: allowance_id)
        allowance && remainder_of(allowance)
      end
    end

    def obligate(allowance_id:, amount_cents:, currency_iso:, referral_identifier:, recorded_by_identifier:)
      guard_ambient_tenant!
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
    def request_problem(allowance_id, amount_cents, currency_iso, referral_identifier, recorded_by_identifier)
      return "allowance_id must be an Integer" unless allowance_id.nil? || allowance_id.instance_of?(Integer)
      return "amount_cents must be a positive Integer number of cents" unless positive_whole_cents?(amount_cents)
      return "currency_iso is required" unless present_string?(currency_iso)
      return "referral_identifier is required" unless present_string?(referral_identifier)
      return "recorded_by_identifier is required" unless present_string?(recorded_by_identifier)

      nil
    end

    def positive_whole_cents?(value)
      value.instance_of?(Integer) && value.between?(1, MAX_AMOUNT_CENTS)
    end

    def present_string?(value)
      value.is_a?(String) && value.strip.present?
    end

    def obligate_in_transaction(request)
      ActiveRecord::Base.transaction do
        require_read_committed!
        obligate_locked(request)
      end
    rescue ActiveRecord::RecordInvalid => e
      invalid_request(e.record.errors.full_messages.to_sentence)
    end

    def obligate_locked(request)
      allowance = PrcBudgetAllowance.lock.find_by(id: request[:allowance_id])
      return could_not_determine("no allowance in this tenant has that id") if allowance.nil?
      if allowance.currency_iso != request[:currency_iso]
        return invalid_request("currency_iso does not match the allowance's currency")
      end

      remaining = remainder_of(allowance)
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

    # Integer arithmetic only. The database sums bigint into numeric, so a
    # large total cannot overflow, and Ruby Integers are unbounded.
    def remainder_of(allowance)
      obligated = PrcBudgetObligation.where(prc_budget_allowance_id: allowance.id).sum(:amount_cents)
      allowance.amount_cents - Integer(obligated)
    end

    # The lock makes a later obligation wait, but only a fresh per-statement
    # snapshot lets it see the earlier one once it gets the lock.
    def require_read_committed!
      level = ActiveRecord::Base.connection.select_value("SELECT current_setting('transaction_isolation')")
      return if level == "read committed"

      raise ActiveRecord::TransactionIsolationError,
        "PrcBudgetLedger#obligate needs READ COMMITTED, got #{level.inspect}"
    end

    def invalid_request(reason)
      Result.new(status: :invalid_request, reason: reason)
    end

    def could_not_determine(reason)
      Result.new(status: :could_not_determine, reason: reason)
    end
  end
end
