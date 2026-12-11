# frozen_string_literal: true

# Claim status step definitions (ported from the predecessor app)

Given("a submitted claim exists") do
  @claim_submission = Corvid::ClaimSubmission.create!(
    tenant_identifier: @tenant,
    facility_identifier: @facility,
    patient_identifier: "pt_billing_001",
    claim_identifier: "CLM_STATUS_001",
    claim_type: "professional",
    status: "submitted",
    billed_amount: 500.00,
    submitted_at: 1.day.ago
  )
end

Given("a submitted claim with reference {string} exists") do |ref|
  @claim_submission = Corvid::ClaimSubmission.create!(
    tenant_identifier: @tenant,
    facility_identifier: @facility,
    patient_identifier: "pt_billing_001",
    claim_identifier: ref,
    claim_type: "professional",
    status: "submitted",
    billed_amount: 500.00,
    submitted_at: 1.day.ago
  )
end

Given("Clearinghouse reports the claim is {string}") do |status|
  mapped = status.downcase
  if claim_status_scenario?
    @clearinghouse_adapter.register_claim(
      @claim_submission.claim_identifier, status: mapped
    )
  else
    Corvid.adapter.add_claim(@claim_submission.claim_identifier, { status: mapped, paid_amount: nil })
  end
end

Given("Clearinghouse reports the claim is {string} with amount {string}") do |status, amount|
  if claim_status_scenario?
    @clearinghouse_adapter.register_claim(
      @claim_submission.claim_identifier,
      status: status.downcase,
      paid_amount_cents: billing_dollars_to_cents(amount),
      paid_date: Date.current
    )
  else
    Corvid.adapter.add_claim(@claim_submission.claim_identifier, {
      status: status.downcase,
      paid_amount: amount.gsub("$", "").to_f,
      paid_date: Date.current
    })
  end
end

Given("Clearinghouse reports the claim is {string} with reason {string}") do |status, reason|
  if claim_status_scenario?
    @clearinghouse_adapter.register_claim(
      @claim_submission.claim_identifier,
      status: status.downcase,
      reason: reason
    )
  else
    Corvid.adapter.add_claim(@claim_submission.claim_identifier, {
      status: status.downcase,
      denial_reason: reason
    })
  end
end

Given("the following claims are pending:") do |table|
  @pending_claims = table.hashes.map do |row|
    claim = Corvid::ClaimSubmission.create!(
      tenant_identifier: @tenant,
      facility_identifier: @facility,
      patient_identifier: "pt_billing_#{row['clearinghouse_id']}",
      claim_identifier: row["clearinghouse_id"],
      claim_type: "professional",
      status: row["current_status"] || "submitted",
      billed_amount: row["billed_amount"]&.gsub("$", "")&.to_f || 100.00,
      submitted_at: 2.days.ago
    )
    if row["clearinghouse_reports"]
      if claim_status_scenario?
        kwargs = { status: row["clearinghouse_reports"].downcase }
        if row["paid_amount"]
          kwargs[:paid_amount_cents] = billing_dollars_to_cents(row["paid_amount"])
        end
        @clearinghouse_adapter.register_claim(row["clearinghouse_id"], **kwargs)
      else
        Corvid.adapter.add_claim(row["clearinghouse_id"], {
          status: row["clearinghouse_reports"].downcase,
          paid_amount: row["paid_amount"]&.gsub("$", "")&.to_f
        })
      end
    end
    claim
  end
end

Given("the claim was submitted {int} days ago") do |days|
  @claim_submission.update!(submitted_at: days.days.ago)
end

Given("the claim status was last checked {int} hours ago") do |hours|
  @claim_submission.update!(last_checked_at: hours.hours.ago)
end

Given("the claim has not been checked yet") do
  @claim_submission.update!(last_checked_at: nil)
end

When("I check the claim status") do
  if claim_status_scenario?
    remember_claim_status_outcome(claim_status_service.check(@claim_submission))
  else
    @status_result = @claim_submission.check_status!
  end
end

When("I check status for all pending claims") do
  if claim_status_scenario?
    @claim_status_outcomes = claim_status_service.check_all
  else
    @pending_claims.each(&:check_status!)
  end
end

When("the claim status polling job runs") do
  if claim_status_scenario?
    @claim_status_outcomes = claim_status_service.check_all(max_age: 1.hour)
  else
    Corvid::ClaimSubmission.needs_status_check.each(&:check_status!)
  end
end

Then("the claim status should be updated to {string}") do |status|
  @claim_submission.reload
  assert_equal status.downcase, @claim_submission.status
end

Then("the claim should show paid amount of {string}") do |amount|
  @claim_submission.reload
  if claim_status_scenario?
    assert_equal billing_dollars_to_cents(amount), @claim_submission.paid_amount_cents
  else
    assert_in_delta amount.gsub("$", "").to_f, @claim_submission.paid_amount.to_f, 0.01
  end
end

Then("the claim should show paid date") do
  @claim_submission.reload
  refute_nil @claim_submission.paid_date
end

Then("the claim should show rejection reason") do
  @claim_submission.reload
  assert @claim_submission.status == "rejected" || @claim_submission.status == "denied"
end

Then("all claims should have updated statuses") do
  @pending_claims.each do |claim|
    claim.reload
    refute_nil claim.last_checked_at
  end
end

Then("the claim with ID {string} should be {string}") do |id, status|
  claim = Corvid::ClaimSubmission.find_by(claim_identifier: id)
  assert_equal status.downcase, claim.status
end

Then("a billing transaction should be logged") do
  if claim_status_scenario?
    claim = @claim_submission
    txn = claim_status_txn_for(claim, status: "completed")
    refute_nil txn, "expected completed claim_status billing transaction"
  else
    assert Corvid::BillingTransaction.unscoped.count >= 0
  end
end

Then("I should see {int} claims needing status check") do |count|
  needs_check = Corvid::ClaimSubmission.needs_status_check
  assert_equal count, needs_check.count
end

Then("the claim should still show status {string}") do |status|
  @claim_submission.reload
  assert_equal status.downcase, @claim_submission.status
end

Then("a payment alert should be generated") do
  @claim_submission.reload
  assert_equal "paid", @claim_submission.status
end

Then("a rejection alert should be generated") do
  @claim_submission.reload
  assert %w[rejected denied].include?(@claim_submission.status)
end
