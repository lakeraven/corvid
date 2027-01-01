# frozen_string_literal: true

# Medical priority step definitions

Given("the service request urgency is {string}") do |urgency|
  @service_request = OpenStruct.new(
    emergent?: urgency == "EMERGENT",
    urgent?: urgency == "URGENT",
    medical_priority_level: nil,
    reason_for_referral: "Test referral",
    diagnosis_codes: nil,
    procedure_codes: nil,
    urgency: urgency
  )
  @referral.define_singleton_method(:service_request) { @service_request }
end

Given("the service request urgency is nil") do
  @service_request = OpenStruct.new(
    emergent?: false,
    urgent?: false,
    medical_priority_level: nil,
    reason_for_referral: nil,
    diagnosis_codes: nil,
    procedure_codes: nil,
    urgency: nil
  )
end

When("medical priority is assigned") do
  # Stub service_request on the referral so MedicalPriorityService.assign can read it
  sr = @service_request
  @referral.define_singleton_method(:service_request) { sr }
  @priority_result_value = Corvid::MedicalPriorityService.assign(@referral)
  # Don't reload — that would lose the singleton method and the just-saved values
end

When("medical priority is assigned without a service request") do
  @priority_result_value = Corvid::MedicalPriorityService.assign(@referral)
end

When("medical priority is assessed") do
  @priority_result = Corvid::MedicalPriorityService.assess(@service_request)
end

Then("the priority level should be {int}") do |level|
  if @priority_result
    assert_equal level, @priority_result.priority_level
  else
    actual = Corvid::PrcReferral.find(@referral.id).medical_priority
    assert_equal level, actual
  end
end

Then("the priority system should be {string}") do |system|
  if @priority_result
    assert_equal system, @priority_result.priority_system
  else
    actual = Corvid::PrcReferral.find(@referral.id).priority_system
    assert_equal system, actual
  end
end

Then("the priority name should include {string}") do |name|
  result = @priority_result || Corvid::MedicalPriorityService.assess(@service_request)
  assert_includes result.priority_name, name,
    "Expected priority name to include '#{name}' but got '#{result.priority_name}'"
end

Then("the funding score should be {int}") do |score|
  assert_equal score, @priority_result.funding_priority_score
end

Then("the result should be essential") do
  assert @priority_result.essential?, "Expected result to be essential"
end

Then("the result should not be essential") do
  refute @priority_result.essential?, "Expected result to not be essential"
end

Then("the result should be necessary") do
  assert @priority_result.necessary?, "Expected result to be necessary"
end

Then("the result should not be necessary") do
  refute @priority_result.necessary?, "Expected result to not be necessary"
end

Then("the referral should have medical priority set") do
  fresh = Corvid::PrcReferral.find(@referral.id)
  refute_nil fresh.medical_priority, "Expected referral to have medical priority"
end

Then("the referral priority system should be {string}") do |system|
  fresh = Corvid::PrcReferral.find(@referral.id)
  assert_equal system, fresh.priority_system
end

Then("the priority should be unknown") do
  assert_equal :unknown, @priority_result_value
end

# -- medical priority review (#1241) -------------------------------------------

REVIEWER_IDENTIFIER = "usr_reviewer"
PRIORITY_REVIEW_RATIONALE = "SYNTHETIC_FEATURE_PRIORITY_REVIEW_RATIONALE"
PRIORITY_REVIEW_TIME = Time.zone.local(2001, 3, 17, 12, 0, 0)

Given("a referral in priority assignment with automatic medical priority {int}") do |level|
  Corvid::TenantContext.current_tenant_identifier = @tenant if @tenant
  if @referral.draft?
    @referral.submit!
    @referral.begin_eligibility_review!
    checklist = @referral.eligibility_checklist || @referral.create_eligibility_checklist!(
      facility_identifier: @facility
    )
    Corvid::EligibilityChecklist::NON_APPROVAL_ITEMS.each do |item|
      fields = Corvid::EligibilityChecklist::ITEM_FIELDS.fetch(item)
      kwargs = {}
      kwargs[:source] = "manual" if fields.key?(:source)
      kwargs[:by] = "clerk_feat" if fields.key?(:by)
      checklist.verify_item!(item, **kwargs)
    end
    @referral.request_management_approval!
    @referral.pending_approval_by = "pr_mgr_feat"
    @referral.approve_management!
    exhaust_alternate_resources!(@referral)
    @referral.verify_alternate_resources!
  end

  urgency = { 1 => "EMERGENT", 2 => "URGENT", 3 => "ROUTINE" }.fetch(level)
  @service_request = OpenStruct.new(
    emergent?: urgency == "EMERGENT",
    urgent?: urgency == "URGENT",
    medical_priority_level: nil,
    reason_for_referral: "Test referral",
    diagnosis_codes: nil,
    procedure_codes: nil,
    urgency: urgency
  )
  sr = @service_request
  @referral.define_singleton_method(:service_request) { sr }
  assert_equal level, Corvid::MedicalPriorityService.assign(@referral)
  @referral.reload
  assert_equal "priority_assignment", @referral.status
  exhaust_alternate_resources!(@referral)
end

When("priority assignment is completed without a review") do
  @priority_completion_error = nil
  begin
    @referral.update!(flagged_for_review: false, estimated_cost: 5_000)
    @referral.complete_priority_assignment!
  rescue AASM::InvalidTransition => error
    @priority_completion_error = error
  end
end

When("a reviewer confirms medical priority {int} with a rationale") do |priority|
  travel_to(PRIORITY_REVIEW_TIME) do
    @priority_review_result = Corvid::MedicalPriorityService.review(
      @referral,
      priority: priority,
      reviewer: REVIEWER_IDENTIFIER,
      rationale: PRIORITY_REVIEW_RATIONALE
    )
    @referral.reload
  end
end

When("a reviewer attempts to confirm medical priority {int} without a rationale") do |_priority|
  @priority_review_error = nil
  begin
    Corvid::MedicalPriorityService.review(
      @referral,
      priority: 2,
      reviewer: REVIEWER_IDENTIFIER,
      rationale: nil
    )
  rescue Corvid::MedicalPriorityService::ReviewRefused => error
    @priority_review_error = error
  end
end

Then("the referral should not be authorized") do
  refute_equal "authorized", @referral.status
end

Then("authorization should be blocked with {string}") do |blocker|
  assert_includes @referral.authorization_blockers, blocker
  assert_includes @referral.committee_approval_blockers, blocker
end

Then("the referral should record priority review metadata for priority {int}") do |priority|
  assert_equal REVIEWER_IDENTIFIER, @referral.priority_reviewed_by_identifier
  assert_equal PRIORITY_REVIEW_TIME, @referral.priority_reviewed_at
  assert_equal priority, @referral.reviewed_medical_priority
  assert_equal priority, @referral.medical_priority
  refute_nil @referral.priority_review_rationale_token
end

Then("priority assignment may complete to authorized") do
  @referral.update!(flagged_for_review: false, estimated_cost: 5_000)
  exhaust_alternate_resources!(@referral)
  assert @referral.complete_priority_assignment!
  assert_equal "authorized", @referral.reload.status
end

Then("the referral should have medical priority {int} and automatic medical priority {int}") do |priority, automatic|
  assert_equal priority, @referral.medical_priority
  assert_equal automatic, @referral.automatic_medical_priority
  assert_equal priority, @referral.reviewed_medical_priority
end

Then("the priority review should be refused") do
  assert_kind_of Corvid::MedicalPriorityService::ReviewRefused, @priority_review_error
end
