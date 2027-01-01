# frozen_string_literal: true

# Steps for features/provider_census.feature (corvid#1163). Synthetic identifiers only.

After("@provider_census") do
  Corvid::CensusEntry.unscoped.delete_all if Corvid.const_defined?(:CensusEntry, false)
  Corvid::TenantContext.reset!
end

def census_admit_payload(stay:, provider:, facility:, unit:, admitted_on:)
  {
    type: :admit,
    stay_identifier: stay,
    provider_token: provider,
    facility_identifier: facility,
    unit: unit,
    admitted_on: Date.iso8601(admitted_on),
    role: :attending,
    patient_token: "pt_synthetic-001",
    coverage_token: "cov_synthetic-001"
  }
end

def census_discharge_payload(stay:, discharged_on:)
  {
    type: :discharge,
    stay_identifier: stay,
    discharged_on: Date.iso8601(discharged_on),
    facility_identifier: "FAC-A"
  }
end

Given("census tenant {string} with no census rows") do |tenant|
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = tenant
  @census_tenant = tenant
  Corvid::TenantContext.with_tenant(tenant) do
    assert_equal 0, Corvid::CensusEntry.count if Corvid.const_defined?(:CensusEntry, false)
  end
end

Given("census tenant {string} with stay {string} admitted on {word} for provider {string}") do |tenant, stay, iso_date, provider|
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = tenant
  @census_tenant = tenant
  payload = census_admit_payload(
    stay: stay, provider: provider, facility: "FAC-A", unit: "3W", admitted_on: iso_date
  )
  Corvid::TenantContext.with_tenant(tenant) do
    result = Corvid::Census.apply(payload)
    assert result.applied?, "admit setup failed: #{result.reason}"
  end
end

Given("no census tenant is set") do
  Corvid::TenantContext.reset!
  @census_tenant = nil
end

When("an admit event is applied for stay {string} provider {string} facility {string} unit {string} on {word}") do |stay, provider, facility, unit, iso_date|
  payload = census_admit_payload(
    stay: stay, provider: provider, facility: facility, unit: unit, admitted_on: iso_date
  )
  @census_apply_block = lambda do
    if @census_tenant
      Corvid::TenantContext.with_tenant(@census_tenant) { Corvid::Census.apply(payload) }
    else
      Corvid::Census.apply(payload)
    end
  end
  @census_result = @census_apply_block.call if @census_tenant
end

When("a discharge event is applied for stay {string} on {word}") do |stay, iso_date|
  payload = census_discharge_payload(stay: stay, discharged_on: iso_date)
  Corvid::TenantContext.with_tenant(@census_tenant) do
    @census_result = Corvid::Census.apply(payload)
  end
end

When("census event type {string} is applied for stay {string}") do |event_type, stay|
  payload = census_admit_payload(
    stay: stay, provider: "prov-tok-1", facility: "FAC-A", unit: "3W", admitted_on: "2001-03-17"
  ).merge(type: event_type)
  Corvid::TenantContext.with_tenant(@census_tenant) do
    @census_result = Corvid::Census.apply(payload)
  end
end

When("a discharge event is applied for stay {string}") do |stay|
  payload = { type: :discharge, stay_identifier: stay, discharged_on: Date.new(2001, 3, 20) }
  Corvid::TenantContext.with_tenant(@census_tenant) do
    @census_result = Corvid::Census.apply(payload)
  end
end

Then("the provider census for {string} on {word} lists stay {string}") do |provider, iso_date, stay|
  Corvid::TenantContext.with_tenant(@census_tenant) do
    entries = Corvid::Census.for_provider(provider, on: Date.iso8601(iso_date))
    identifiers = entries.map(&:stay_identifier)
    assert_includes identifiers, stay
  end
end

Then("the provider census for {string} on {word} does not list stay {string}") do |provider, iso_date, stay|
  Corvid::TenantContext.with_tenant(@census_tenant) do
    entries = Corvid::Census.for_provider(provider, on: Date.iso8601(iso_date))
    refute_includes entries.map(&:stay_identifier), stay
  end
end

Then("the census event is refused with reason {word}") do |reason|
  refute @census_result.applied?
  assert_equal reason.to_sym, @census_result.reason
end

Then("no census row is stored") do
  Corvid::TenantContext.with_tenant(@census_tenant) do
    assert_equal 0, Corvid::CensusEntry.count
  end
end

Then("census apply raises missing tenant before any census write") do
  count_before = Corvid::CensusEntry.unscoped.count if Corvid.const_defined?(:CensusEntry, false)
  count_before ||= 0
  assert_raises(Corvid::MissingTenantContextError) { @census_apply_block.call }
  count_after = Corvid::CensusEntry.unscoped.count if Corvid.const_defined?(:CensusEntry, false)
  count_after ||= 0
  assert_equal count_before, count_after
end
