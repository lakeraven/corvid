# frozen_string_literal: true

require "bigdecimal"

module ClaimStatusBillingHelpers
  def claim_status_scenario?
    defined?(@clearinghouse_adapter) && @clearinghouse_adapter
  end

  def billing_dollars_to_cents(amount)
    normalized = amount.to_s.delete("$").delete(",")
    (BigDecimal(normalized) * 100).to_i
  end

  def claim_status_service
    @claim_status_service ||= Corvid::ClaimStatusService.new(
      tenant: @tenant,
      facility: @facility,
      adapter: @clearinghouse_adapter
    )
  end

  def remember_claim_status_outcome(outcome)
    @claim_status_outcomes ||= []
    @last_claim_status_outcome = outcome
    @claim_status_outcomes << outcome
  end

  def claim_status_txn_for(claim, status: nil)
    scope = Corvid::BillingTransaction.unscoped.where(
      tenant_identifier: claim.tenant_identifier,
      transaction_type: "claim_status",
      reference_identifier: claim.claim_identifier
    )
    scope = scope.where(status: status) if status
    scope.order(created_at: :desc).first
  end
end

World(ClaimStatusBillingHelpers)

Before("@claim-status") do
  @clearinghouse_adapter = Corvid::Billing::MockClearinghouseAdapter.new
  @claim_status_service = nil
  @claim_status_outcomes = []
  @last_claim_status_outcome = nil
  @check_error = nil
end
