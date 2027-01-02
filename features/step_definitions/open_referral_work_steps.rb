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

def open_referral_work_reported_at_for_date(iso_date)
  year, month, day = iso_date.split("-").map(&:to_i)
  Time.utc(year, month, day, 12, 0, 0)
end

def care_delivery_status_for(referral)
  Corvid::ReferralFulfilment.status(referral)
end

def capture_open_referral_work_snapshot
  referral = open_referral_work_referral_from_db
  {
    attributes: referral.attributes,
    fulfilment_report_count: Corvid::ReferralFulfilmentReport.where(prc_referral_id: referral.id).count,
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

def create_open_referral_work_authorized_referral!(patient_identifier)
  kase = Corvid::Case.create!(
    patient_identifier: patient_identifier,
    facility_identifier: OPEN_REFERRAL_WORK_FACILITY
  )
  referral = Corvid::PrcReferral.create!(
    case: kase,
    referral_identifier: "ref_1335_#{patient_identifier}",
    facility_identifier: OPEN_REFERRAL_WORK_FACILITY,
    status: "priority_assignment"
  )
  exhaust_alternate_resources!(referral)
  referral.authorize!
  referral.reload
end

Given("an authorized referral for synthetic patient {string} to a receiving specialist") do |patient_identifier|
  @open_referral_work_tenant = OPEN_REFERRAL_WORK_TENANT
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = @open_referral_work_tenant
  Corvid::TenantContext.with_tenant(@open_referral_work_tenant) do
    @referral = create_open_referral_work_authorized_referral!(patient_identifier)
    assert_equal "authorized", @referral.status
    assert_equal 0, Corvid::ReferralFulfilmentReport.where(prc_referral_id: @referral.id).count

    refute_equal "P-2", patient_identifier
    decoy = create_open_referral_work_authorized_referral!("P-2")
    assert_equal "authorized", decoy.status
    Corvid::ReferralFulfilment.record_external_report!(
      decoy,
      source: "receiving_specialist",
      outcome: "delivered",
      reported_at: OPEN_REFERRAL_WORK_SECOND_REPORTED_AT
    )
    assert_equal "delivered", care_delivery_status_for(decoy.reload)
    assert_equal 1, Corvid::ReferralFulfilmentReport.where(prc_referral_id: decoy.id).count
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
  assert_equal false, Corvid::ReferralFulfilment.billable_for_delivered_care?(referral)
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

Then("the care delivery status is not delivered") do
  referral = open_referral_work_referral_from_db
  assert_equal "not_delivered", care_delivery_status_for(referral)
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

Given("the specialist reported on {word} that the care was not delivered") do |iso_date|
  record_receiving_specialist_report!(
    outcome: "not_delivered",
    reported_at: open_referral_work_reported_at_for_date(iso_date)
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

When("a report dated {word} saying the care was delivered is recorded afterwards") do |iso_date|
  reported_at = open_referral_work_reported_at_for_date(iso_date)
  record_receiving_specialist_report!(
    outcome: "delivered",
    reported_at: reported_at
  )
  referral = open_referral_work_referral_from_db
  reports = referral.fulfilment_reports.chronological.to_a
  assert_equal 2, reports.size, "expected exactly two stored fulfilment reports on the referral"
  assert_equal %w[delivered not_delivered], reports.map(&:outcome)
  persisted = Corvid::ReferralFulfilmentReport.find_by(
    prc_referral_id: referral.id,
    outcome: "delivered",
    reported_at: reported_at,
    source: "receiving_specialist"
  )
  refute_nil persisted, "expected the delivered report to be persisted"
end

Then("both reports are kept in order") do
  referral = open_referral_work_referral_from_db
  reports = referral.fulfilment_reports.chronological.to_a
  assert_equal 2, reports.size
  assert_equal %w[not_delivered delivered], reports.map(&:outcome)
  assert_equal %w[receiving_specialist receiving_specialist], reports.map(&:source)
  assert_equal OPEN_REFERRAL_WORK_FIRST_REPORTED_AT, reports[0].reported_at
  assert_equal OPEN_REFERRAL_WORK_SECOND_REPORTED_AT, reports[1].reported_at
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
  incomplete_tasks = referral.tasks.reload.select(&:incomplete?)
  assert_equal 1, incomplete_tasks.size, "expected exactly one incomplete task on the referral"
  task = incomplete_tasks.first
  assert_equal assignee, task.assignee_identifier
  assert_equal @referral_work_task.id, task.id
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
  assert_equal @open_referral_work_snapshot_before[:attributes], after[:attributes]
  assert_equal @open_referral_work_snapshot_before[:fulfilment_report_count], after[:fulfilment_report_count]
  assert_equal @open_referral_work_snapshot_before[:care_delivery], after[:care_delivery]
  assignee_identifier = @referral_work_task.assignee_identifier
  refute_nil assignee_identifier, "expected referral work task assignee to be present"
  assert assignee_identifier.present?
  referral = open_referral_work_referral_from_db
  incomplete_for_assignee = referral.tasks.select do |task|
    task.incomplete? && task.assignee_identifier == assignee_identifier
  end
  assert_empty incomplete_for_assignee,
               "expected no incomplete task assigned to #{assignee_identifier} after completion"
  assert @referral_work_task.completed?, "expected the task to be completed so the scenario is not vacuous"
  refute_nil @referral_work_task.completed_at
end
