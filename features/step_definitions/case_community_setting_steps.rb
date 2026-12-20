# frozen_string_literal: true

# Issue #902: a Case may sit in a community setting rather than a facility.
# Reuses `a tenant {string} with facility {string}` from
# eligibility_checklist_steps.rb (sets @tenant, @facility and tenant context).

When("I create a community-setting case for patient {string} in community {string}") do |patient, community|
  @community_case = Corvid::Case.create!(
    patient_identifier: patient,
    care_setting: "community",
    community_identifier: community
  )
end

When("I try to create a community-setting case for patient {string} with no community") do |patient|
  @community_case = Corvid::Case.new(patient_identifier: patient, care_setting: "community")
  @community_case_saved = @community_case.save
end

Given("a facility-setting case for patient {string} at facility {string}") do |patient, facility|
  Corvid::Case.create!(
    patient_identifier: patient,
    care_setting: "facility",
    facility_identifier: facility
  )
end

When("I switch to tenant {string} for community-setting cases") do |tenant|
  @tenant = tenant
  Corvid::TenantContext.current_tenant_identifier = tenant
end

Then("the community-setting case is saved in tenant {string}") do |tenant|
  assert @community_case.persisted?
  assert_equal tenant, @community_case.reload.tenant_identifier
  assert_equal "community", @community_case.care_setting
end

Then("the community-setting case has no facility") do
  assert_nil @community_case.reload.facility_identifier
end

Then("the community-setting case's care setting is determined as {string}") do |status|
  assert_equal status.to_sym, @community_case.care_setting_determination.status
end

Then("the facility {string} case listing shows only patient {string}") do |facility, patient|
  assert_equal [ patient ], Corvid::Case.for_facility(facility).pluck(:patient_identifier)
end

Then("a case listing with no facility shows no cases") do
  assert_empty Corvid::Case.for_facility(nil).to_a
end

Then("the community {string} case listing shows no cases") do |community|
  assert_empty Corvid::Case.for_community(community).to_a
end

Then("the community-setting case is rejected on {string}") do |attribute|
  refute @community_case_saved
  assert @community_case.errors[attribute.to_sym].any?, @community_case.errors.full_messages.inspect
end
