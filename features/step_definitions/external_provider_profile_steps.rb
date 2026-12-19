# frozen_string_literal: true

# Steps for features/prc/external_provider_profile.feature (corvid#921).
# Synthetic identifiers and issuer hosts only. Scenarios are not
# transaction-wrapped; clean_corvid_tables! removes the profiles.

Given("tenant {string} has an external provider profile for issuer {string} and subject {string}") do |tenant, issuer, subject|
  Corvid::TenantContext.reset!
  @external_provider_profile = Corvid::TenantContext.with_tenant(tenant) do
    Corvid::ExternalProviderProfile.create!(identity_issuer: issuer, identity_subject: subject)
  end
end

When("the identity with issuer {string} and subject {string} is resolved in tenant {string}") do |issuer, subject, tenant|
  @external_provider_resolution = Corvid::ExternalProviderProfile.resolve(
    tenant_identifier: tenant, issuer: issuer, subject: subject
  )
end

Then("the identity resolves to that external provider profile") do
  resolution = @external_provider_resolution
  assert_equal :found, resolution.outcome
  assert resolution.found?
  assert_nil resolution.reason
  assert_instance_of Corvid::ExternalProviderProfile, resolution.profile
  assert_equal @external_provider_profile.id, resolution.profile.id
end

Then("the identity is determined to have no profile") do
  resolution = @external_provider_resolution
  assert_equal :no_profile, resolution.outcome
  assert_equal :no_matching_profile, resolution.reason
  assert_equal false, resolution.found?
  assert_nil resolution.profile
end

Then("the identity could not be determined because the subject is invalid") do
  resolution = @external_provider_resolution
  assert_equal :could_not_determine, resolution.outcome
  assert_equal :invalid_subject, resolution.reason
  assert_equal false, resolution.found?
  assert_nil resolution.profile
end
