# frozen_string_literal: true

# corvid#925: coverage sponsorship of premiums (synthetic data only).

def coverage_sponsorship_paid_through(value)
  value.to_s.strip.empty? ? nil : Date.iso8601(value)
end

def record_coverage_sponsorship!(sponsor_type:, organization:, coverage:, patient:, cents:, paid_through:)
  travel_to(Date.new(2026, 6, 15)) do
    Corvid::TenantContext.with_tenant(@coverage_sponsorship_tenant) do
      Corvid::CoverageSponsorship.create!(
        patient_identifier: patient,
        coverage_identifier: coverage,
        sponsor_type: sponsor_type,
        sponsoring_organization_identifier: organization,
        premium_amount_cents: cents,
        premium_paid_through: coverage_sponsorship_paid_through(paid_through)
      )
    end
  end
end

def coverage_sponsorship_for(coverage)
  Corvid::TenantContext.with_tenant(@coverage_sponsorship_tenant) do
    Corvid::CoverageSponsorship.for_coverage(
      tenant_identifier: @coverage_sponsorship_tenant,
      coverage_identifier: coverage
    )
  end
end

Given("the coverage sponsorship tenant is {string}") do |tenant|
  @coverage_sponsorship_tenant = tenant
end

When("I record a {string} sponsorship by {string} for coverage {string} of patient {string} with premium {int} cents paid through {string}") do |type, org, coverage, patient, cents, paid_through|
  record_coverage_sponsorship!(
    sponsor_type: type, organization: org, coverage: coverage,
    patient: patient, cents: cents, paid_through: paid_through
  )
end

When("I record a {string} sponsorship by {string} for coverage {string} of patient {string} with an unknown premium paid through {string}") do |type, org, coverage, patient, paid_through|
  record_coverage_sponsorship!(
    sponsor_type: type, organization: org, coverage: coverage,
    patient: patient, cents: nil, paid_through: paid_through
  )
end

Then("the sponsorship for coverage {string} has premium {int} cents") do |coverage, cents|
  sponsorship = coverage_sponsorship_for(coverage)
  refute_nil sponsorship
  assert_equal cents, sponsorship.premium_amount_cents
end

Then("the sponsorship for coverage {string} has a premium of {float} {string}") do |coverage, amount, currency|
  sponsorship = coverage_sponsorship_for(coverage)
  expected_cents = (BigDecimal(amount.to_s) * 100).to_i
  assert_equal Money.new(expected_cents, currency), sponsorship.premium_amount
end

Then("the sponsorship for coverage {string} has an unknown premium amount") do |coverage|
  sponsorship = coverage_sponsorship_for(coverage)
  refute_nil sponsorship
  assert_nil sponsorship.premium_amount_cents
  assert_nil sponsorship.premium_amount
  assert_equal false, sponsorship.premium_amount_known?
end

Then("the premium status for coverage {string} as of {string} is {string}") do |coverage, as_of, status|
  sponsorship = coverage_sponsorship_for(coverage)
  refute_nil sponsorship
  assert_equal status.to_sym, sponsorship.premium_status(as_of: Date.iso8601(as_of))
end
