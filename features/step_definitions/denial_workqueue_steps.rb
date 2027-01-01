# frozen_string_literal: true

Given("tenant {string} with a submitted claim") do |tenant|
  @tenant = tenant
  @facility = "fac_example"
  Corvid::TenantContext.current_tenant_identifier = tenant
  @claim = Corvid::ClaimSubmission.create!(
    tenant_identifier: tenant,
    facility_identifier: @facility,
    patient_identifier: "pt_example_1",
    claim_identifier: "CLM_DWI_FE_BASE",
    claim_type: "professional",
    status: "accepted",
    billed_amount: 400.00,
    service_date: Date.new(2001, 3, 17),
    submitted_at: 2.days.ago
  )
end

Given("tenant {string} has an open denial work item in queue {string}") do |tenant, queue|
  @facility ||= "fac_other"
  Corvid::TenantContext.with_tenant(tenant) do
    claim = Corvid::ClaimSubmission.create!(
      tenant_identifier: tenant,
      facility_identifier: @facility,
      patient_identifier: "pt_other_1",
      claim_identifier: "CLM_DWI_OTHER_1",
      claim_type: "professional",
      status: "accepted",
      billed_amount: 400.00,
      service_date: Date.new(2001, 3, 17),
      submitted_at: 2.days.ago
    )
    Corvid::DenialWorkItem.create!(
      claim_submission: claim,
      tenant_identifier: tenant,
      work_queue: queue,
      outcome: "denied",
      status: "open",
      adjustment_codes: %w[CO-197],
      billed_amount_cents: 40_000,
      paid_amount_cents: 0,
      adjustment_amount_cents: 40_000,
      patient_responsibility_cents: 0,
      currency_iso: "USD",
      remittance_digest: "dig-other-#{tenant}"
    )
  end
end

When("remittance denies claim {string} with code {string} for {string}") do |claim_ref, code, amount|
  @tenant ||= "tnt_example"
  @facility ||= "fac_example"
  Corvid::TenantContext.with_tenant(@tenant) do
    unless Corvid::ClaimSubmission.exists?(claim_identifier: claim_ref)
      Corvid::ClaimSubmission.create!(
        tenant_identifier: @tenant,
        facility_identifier: @facility,
        patient_identifier: "pt_example_1",
        claim_identifier: claim_ref,
        claim_type: "professional",
        status: "accepted",
        billed_amount: 400.00,
        service_date: Date.new(2001, 3, 17),
        submitted_at: 2.days.ago
      )
    end
  end

  @current_remittance = {
    remittance_identifier: "REM_#{claim_ref}",
    payer_name: "Test Payer",
    payment_date: Date.new(2001, 3, 17),
    total_paid: 0,
    line_items: [
      {
        claim_identifier: claim_ref,
        paid_amount: 0,
        status: "denied",
        adjustment_codes: [ "#{code}:#{amount}" ]
      }
    ]
  }
end

When("I process that remittance") do
  Corvid::TenantContext.with_tenant(@tenant) do
    Corvid::RemittanceProcessor.call([ @current_remittance ], adapter: empty_history_adapter)
  end
end

When("I process that remittance again") do
  step "I process that remittance"
end

When("staff in tenant {string} list open denial work items in queue {string}") do |tenant, queue|
  Corvid::TenantContext.with_tenant(tenant) do
    older = Corvid::ClaimSubmission.create!(
      tenant_identifier: tenant,
      facility_identifier: @facility,
      patient_identifier: "pt_example_1",
      claim_identifier: "CLM_DWI_FE_OLD",
      claim_type: "professional",
      status: "accepted",
      billed_amount: 400.00,
      service_date: Date.new(2001, 3, 17),
      submitted_at: 3.days.ago
    )
    newer = Corvid::ClaimSubmission.create!(
      tenant_identifier: tenant,
      facility_identifier: @facility,
      patient_identifier: "pt_example_1",
      claim_identifier: "CLM_DWI_FE_NEW",
      claim_type: "professional",
      status: "accepted",
      billed_amount: 400.00,
      service_date: Date.new(2001, 3, 17),
      submitted_at: 1.day.ago
    )
    Corvid::DenialWorkItem.create!(
      claim_submission: older,
      tenant_identifier: tenant,
      work_queue: queue,
      outcome: "denied",
      status: "open",
      adjustment_codes: %w[CO-197],
      billed_amount_cents: 40_000,
      paid_amount_cents: 0,
      adjustment_amount_cents: 40_000,
      patient_responsibility_cents: 0,
      currency_iso: "USD",
      remittance_digest: "dig-fe-old"
    )
    travel 1.second
    Corvid::DenialWorkItem.create!(
      claim_submission: newer,
      tenant_identifier: tenant,
      work_queue: queue,
      outcome: "denied",
      status: "open",
      adjustment_codes: %w[CO-197],
      billed_amount_cents: 40_000,
      paid_amount_cents: 0,
      adjustment_amount_cents: 40_000,
      patient_responsibility_cents: 0,
      currency_iso: "USD",
      remittance_digest: "dig-fe-new"
    )

    @listed_denial_items = Corvid::DenialWorkItem.open_in_queue(queue).to_a
  end
end

Then("there is one open denial work item in queue {string} for tenant {string}") do |queue, tenant|
  Corvid::TenantContext.with_tenant(tenant) do
    items = Corvid::DenialWorkItem.open_in_queue(queue)
    assert_equal 1, items.count
    assert_equal "open", items.first.status
    assert_equal tenant, items.first.tenant_identifier
  end
end

Then("there is exactly one denial work item for claim {string}") do |claim_ref|
  Corvid::TenantContext.with_tenant(@tenant) do
    claim = Corvid::ClaimSubmission.find_by!(claim_identifier: claim_ref)
    assert_equal 1, Corvid::DenialWorkItem.where(claim_submission: claim).count
  end
end

Then("they see only tenant {string} items oldest first") do |tenant|
  assert @listed_denial_items.any?, "expected a listing of denial work items"
  assert @listed_denial_items.all? { |item| item.tenant_identifier == tenant }
  created = @listed_denial_items.map(&:created_at)
  assert_equal created, created.sort
end

Then("staff {string} assigns the listed denial work item to themselves") do |staff_id|
  item = @listed_denial_items.first
  item.assign_to!(staff_id)
  assert_equal staff_id, item.reload.assigned_to_identifier
end

def empty_history_adapter
  Object.new.tap do |adapter|
    adapter.define_singleton_method(:fetch_remittances) { |date_range: nil| [] }
  end
end
