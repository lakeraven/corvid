# frozen_string_literal: true

# Steps for features/prc/open_referral_work.feature. Synthetic identifiers only.
# Reuses "a tenant ... with facility ...", "an authorized PRC referral ... for
# patient ..." and "the referral status should be ..." from other step files.

def record_care_report(source, outcome, iso_date)
  Corvid::ReferralFulfilment.record_external_report!(
    @referral,
    source: source,
    outcome: outcome,
    reported_at: Time.utc(*iso_date.split("-").map(&:to_i))
  )
  @referral.reload
end

Given("the receiving specialist reported the care as {string} on {word}") do |outcome, iso_date|
  record_care_report("receiving_specialist", outcome, iso_date)
end

When("the receiving specialist reports the care as {string} on {word}") do |outcome, iso_date|
  record_care_report("receiving_specialist", outcome, iso_date)
end

When("staff report the care as {string} on {word}") do |outcome, iso_date|
  record_care_report("staff", outcome, iso_date)
end

Then("the referral's care delivery status should be {string}") do |status|
  assert_equal status, Corvid::ReferralFulfilment.status(@referral.reload)
end

Then("the referral should be billable for delivered care") do
  assert Corvid::ReferralFulfilment.billable_for_delivered_care?(@referral.reload)
end

Then("the referral should not be billable for delivered care") do
  refute Corvid::ReferralFulfilment.billable_for_delivered_care?(@referral.reload)
end

Then("the referral should have {int} care delivery report(s)") do |count|
  assert_equal count, @referral.reload.fulfilment_reports.count
end

Given("a task {string} is assigned to practitioner {string} on the referral") do |description, practitioner|
  @referral_task = @referral.tasks.create!(
    tenant_identifier: @referral.tenant_identifier,
    facility_identifier: @referral.facility_identifier,
    description: description,
    status: :pending,
    assignee_identifier: practitioner
  )
end

When("that task is completed") do
  @referral_task.update!(status: :completed)
end

Then("the referral should have {int} incomplete task(s)") do |count|
  assert_equal count, @referral.reload.tasks.incomplete.count
end

Then("the referral's incomplete task should be assigned to practitioner {string}") do |practitioner|
  task = @referral.reload.tasks.incomplete.sole
  assert_equal practitioner, task.assignee_identifier
end
