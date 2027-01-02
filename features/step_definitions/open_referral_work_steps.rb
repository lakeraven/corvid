# frozen_string_literal: true

# Steps for features/referrals/open_referral_work.feature (corvid#1335).
# Synthetic identifiers only.

OPEN_REFERRAL_WORK_TENANT = "tnt_1335"
OPEN_REFERRAL_WORK_FACILITY = "fac_1335"
OPEN_REFERRAL_WORK_FIRST_REPORTED_AT = Time.utc(2001, 3, 17, 12, 0, 0).freeze
OPEN_REFERRAL_WORK_SECOND_REPORTED_AT = Time.utc(2001, 3, 18, 12, 0, 0).freeze

def open_referral_work_referral_from_db
  Corvid::TenantContext.with_tenant(@open_referral_work_tenant) do
    Corvid::PrcReferral.find(@referral.id)
  end
end

def care_delivery_status_for(referral)
  Corvid::ReferralFulfilment.status(referral)
end

def capture_open_referral_work_snapshot
  referral = open_referral_work_referral_from_db
  {
    status: referral.status,
    care_delivery: care_delivery_status_for(referral)
  }
end

def record_receiving_specialist_report!(outcome:, reported_at:)
  Corvid::TenantContext.with_tenant(@open_referral_work_tenant) do
    referral = open_referral_work_referral_from_db
    Corvid::ReferralFulfilment.record_external_report!(
      referral,
      source: "receiving_specialist",
      outcome: outcome,
      reported_at: reported_at
    )
  end
end

Given("an authorized referral for synthetic patient {string} to a receiving specialist") do |patient_identifier|
  @open_referral_work_tenant = OPEN_REFERRAL_WORK_TENANT
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = @open_referral_work_tenant
  Corvid::TenantContext.with_tenant(@open_referral_work_tenant) do
    kase = Corvid::Case.create!(
      patient_identifier: patient_identifier,
      facility_identifier: OPEN_REFERRAL_WORK_FACILITY
    )
    @referral = Corvid::PrcReferral.create!(
      case: kase,
      referral_identifier: "ref_1335_#{patient_identifier}",
      facility_identifier: OPEN_REFERRAL_WORK_FACILITY,
      status: "authorized",
      authorization_number: "AUTH-1335-#{patient_identifier}"
    )
    assert_equal "authorized", @referral.reload.status
    assert_equal 0, Corvid::ReferralFulfilmentReport.where(prc_referral_id: @referral.id).count
  end
end

When("no care delivery report has been recorded") do
  Corvid::TenantContext.with_tenant(@open_referral_work_tenant) do
    referral = open_referral_work_referral_from_db
    count = Corvid::ReferralFulfilmentReport.where(prc_referral_id: referral.id).count
    assert_equal 0, count, "expected no fulfilment reports for referral #{referral.id}, found #{count}"
  end
end

Then("the referral's care delivery status is awaiting report") do
  referral = open_referral_work_referral_from_db
  assert_equal "awaiting_report", care_delivery_status_for(referral)
end

Then("the referral is not billable for delivered care") do
  referral = open_referral_work_referral_from_db
  refute Corvid::ReferralFulfilment.billable_for_delivered_care?(referral)
end

When("the receiving specialist reports the care as delivered") do
  record_receiving_specialist_report!(
    outcome: "delivered",
    reported_at: OPEN_REFERRAL_WORK_SECOND_REPORTED_AT
  )
end

Then("the care delivery status is delivered") do
  referral = open_referral_work_referral_from_db
  assert_equal "delivered", care_delivery_status_for(referral)
end

Then("the referral is still authorized") do
  referral = open_referral_work_referral_from_db
  assert_equal "authorized", referral.status
end

Given("the specialist reported the care as not delivered") do
  record_receiving_specialist_report!(
    outcome: "not_delivered",
    reported_at: OPEN_REFERRAL_WORK_FIRST_REPORTED_AT
  )
  referral = open_referral_work_referral_from_db
  assert_equal "not_delivered", care_delivery_status_for(referral)
end

When("the specialist later reports it as delivered") do
  record_receiving_specialist_report!(
    outcome: "delivered",
    reported_at: OPEN_REFERRAL_WORK_SECOND_REPORTED_AT
  )
end

Then("both reports are kept in order") do
  referral = open_referral_work_referral_from_db
  reports = referral.fulfilment_reports.chronological.to_a
  assert_equal 2, reports.size
  assert_equal %w[not_delivered delivered], reports.map(&:outcome)
  assert_operator reports[0].reported_at, :<, reports[1].reported_at
end

When("a task {string} is assigned to synthetic staff member {string} on the referral") do |description, assignee|
  Corvid::TenantContext.with_tenant(@open_referral_work_tenant) do
    referral = open_referral_work_referral_from_db
    @referral_work_task = Corvid::Task.create!(
      taskable: referral,
      tenant_identifier: referral.tenant_identifier,
      facility_identifier: referral.facility_identifier,
      description: description,
      assignee_identifier: assignee
    )
  end
end

Then("the referral shows an open task assigned to {string}") do |assignee|
  referral = open_referral_work_referral_from_db
  open_tasks = referral.tasks.reload.select { |task| task.incomplete? && task.assignee_identifier == assignee }
  assert_equal 1, open_tasks.size, "expected exactly one open task for #{assignee.inspect}"
  assert_equal @referral_work_task.id, open_tasks.first.id if @referral_work_task
end

Then("the referral is still authorized with care awaiting report") do
  referral = open_referral_work_referral_from_db
  assert_equal "authorized", referral.status
  assert_equal "awaiting_report", care_delivery_status_for(referral)
end

Given("that task is open") do
  Corvid::TenantContext.with_tenant(@open_referral_work_tenant) do
    referral = open_referral_work_referral_from_db
    @referral_work_task = Corvid::Task.create!(
      taskable: referral,
      tenant_identifier: referral.tenant_identifier,
      facility_identifier: referral.facility_identifier,
      description: "Call patient to reschedule",
      assignee_identifier: "S-1"
    )
    assert @referral_work_task.incomplete?, "expected task to start open"
    @open_referral_work_snapshot_before = capture_open_referral_work_snapshot
  end
end

When("{string} completes the task") do |assignee|
  Corvid::TenantContext.with_tenant(@open_referral_work_tenant) do
    task = Corvid::Task.find(@referral_work_task.id)
    assert_equal assignee, task.assignee_identifier
    task.update!(status: :completed)
    @referral_work_task = task.reload
  end
end

Then("the referral's status and care delivery status are unchanged") do
  after = capture_open_referral_work_snapshot
  refute_nil @open_referral_work_snapshot_before, "snapshot before action was not captured"
  assert_equal @open_referral_work_snapshot_before[:status], after[:status]
  assert_equal @open_referral_work_snapshot_before[:care_delivery], after[:care_delivery]
  assert @referral_work_task.completed?, "expected the task to be completed so the scenario is not vacuous"
  refute_nil @referral_work_task.completed_at
end