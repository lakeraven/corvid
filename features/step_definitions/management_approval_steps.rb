# frozen_string_literal: true

Given("the referral is in {string} status") do |status|
  case status
  when "eligibility_review"
    @referral.submit!
    @referral.begin_eligibility_review!
  when "management_approval"
    @referral.submit!
    @referral.begin_eligibility_review!
    @checklist = checklist_for(@referral) do |c|
      c.update!(
        application_complete: true,
        identity_verified: true,
        insurance_verified: true,
        residency_verified: true,
        enrollment_verified: true,
        clinical_necessity_documented: true,
        management_approved: false
      )
    end
    @referral.reload
    @referral.request_management_approval!
  end
  assert_equal status, @referral.status
end

Given("an eligibility checklist with all non-approval items complete") do
  @checklist = checklist_for(@referral) do |c|
    c.update!(
      application_complete: true,
      identity_verified: true,
      insurance_verified: true,
      residency_verified: true,
      enrollment_verified: true,
      clinical_necessity_documented: true,
      management_approved: false
    )
  end
end

Given("an eligibility checklist with only {int} items complete") do |count|
  @checklist = checklist_for(@referral) do |c|
    c.update!(
      application_complete: count >= 1,
      identity_verified: count >= 2,
      insurance_verified: count >= 3,
      residency_verified: false,
      enrollment_verified: false,
      clinical_necessity_documented: false,
      management_approved: false
    )
  end
end

When("I try to advance directly to alternate resource review") do
  direct_events = @referral.class.aasm.events.select do |event|
    event.transitions.any? do |t|
      Array(t.from).include?(:eligibility_review) &&
        t.to == :alternate_resource_review
    end
  end
  assert_empty direct_events.map(&:name),
    "Expected no direct path from eligibility_review to alternate_resource_review"
end

When("I request management approval") do
  @referral.reload
  @referral.request_management_approval! if @referral.may_request_management_approval?
end

Given("the referral was submitted by {string}") do |submitter_id|
  @referral.update!(submitted_by_identifier: submitter_id)
end

When("manager {string} approves the referral") do |manager_id|
  @referral.pending_approval_by = manager_id
  @referral.approve_management!
end

When("manager {string} attempts to approve the referral") do |manager_id|
  @transition_error = nil
  @referral.pending_approval_by = manager_id
  begin
    @referral.approve_management!
  rescue AASM::InvalidTransition => e
    @transition_error = e
  end
  @referral.reload
end

When("manager {string} returns the referral with reason {string}") do |manager_id, reason|
  @referral.rejecting_by = manager_id
  @referral.rejection_reason = reason
  @referral.reject_management!
end

When("the {string} eligibility item is withdrawn") do |item|
  checklist_for(@referral).unverify_item!(item)
  @referral.reload
end

Then("{string} should be an available transition") do |event_name|
  @referral.reload
  available = @referral.aasm.events(permitted: true).map { |e| e.name.to_s }
  assert_includes available, event_name,
    "Expected #{event_name} to be available; got #{available.inspect}"
end

Then("the eligibility checklist should not have management approval") do
  @checklist = checklist_for(@referral)
  @checklist.reload
  refute @checklist.management_approved, "Expected management approval to be unset"
end

Then("the referral should be in {string} status") do |status|
  assert_equal status, @referral.status
end

Then("the referral should remain in {string} status") do |status|
  assert_equal status, @referral.status
end

Then("the eligibility checklist should have management approval by {string}") do |manager_id|
  @checklist.reload
  assert @checklist.management_approved
  assert_equal manager_id, @checklist.management_approved_by_identifier
end

Then("the eligibility checklist should be complete") do
  @checklist.reload
  assert @checklist.complete?, "Expected checklist to be complete but missing: #{@checklist.missing_items}"
end

Then("the transition should be refused") do
  assert_kind_of AASM::InvalidTransition, @transition_error,
                   "expected AASM::InvalidTransition refusal, got #{@transition_error.inspect}"
end

Then("the transition should not be refused") do
  assert_nil @transition_error,
             "expected no transition refusal, got #{@transition_error.inspect}"
end
