# frozen_string_literal: true

# Steps for features/prc/referral_access_grants.feature (corvid#86).
# Synthetic identifiers only. Scenarios are not transaction-wrapped, so grants
# are removed afterwards: the referral foreign key would otherwise block the
# shared clean_corvid_tables! sweep.

DENIAL_REASON_PHRASES = {
  "no grant" => :no_grant,
  "expired" => :expired,
  "revoked" => :revoked,
  "could not determine" => :could_not_determine
}.freeze

ACCESS_GRANT_T0 = Time.utc(2026, 6, 1, 12, 0, 0)
GRANT_TENANT = "tnt_86"
GRANT_FACILITY = "fac_86"
GRANT_STAFF = "staff_86"

After("@referral_access_grants") do
  Corvid::ReferralAccessGrant.unscoped.delete_all
end

def access_grant_referral_in(tenant, suffix = "feat")
  Corvid::TenantContext.with_tenant(tenant) do
    kase = Corvid::Case.create!(patient_identifier: "pt_86_#{suffix}", facility_identifier: GRANT_FACILITY)
    Corvid::PrcReferral.create!(
      case: kase, referral_identifier: "rf_86_#{suffix}", facility_identifier: GRANT_FACILITY, status: "submitted"
    )
  end
end

def create_access_grant(referral, grantee:, expires_at:, revoked: false)
  Corvid::ReferralAccessGrant.create!(
    prc_referral: referral, facility_identifier: GRANT_FACILITY, grantee_identifier: grantee,
    granted_by_identifier: GRANT_STAFF, expires_at: expires_at
  ).tap do |row|
    row.revoke!(by: "staff_86_revoker") if revoked
  end
end

def denial_reason_for(phrase)
  DENIAL_REASON_PHRASES.fetch(phrase) { raise "unknown denial reason phrase: #{phrase.inspect}" }
end

Given("a referral with no access grants") do
  @grant_tenant = GRANT_TENANT
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = @grant_tenant
  @referral = access_grant_referral_in(@grant_tenant)
end

Given("a referral with an unexpired access grant for external provider {string}") do |grantee|
  step "a referral with no access grants"
  @grantee = grantee
  Corvid::TenantContext.with_tenant(@grant_tenant) do
    travel_to(ACCESS_GRANT_T0) { @grant = create_access_grant(@referral, grantee: grantee, expires_at: ACCESS_GRANT_T0 + 30.days) }
  end
end

Given("a referral with an access grant that expired yesterday") do
  step "a referral with no access grants"
  @grantee = "ext_prov_86"
  Corvid::TenantContext.with_tenant(@grant_tenant) do
    travel_to(ACCESS_GRANT_T0 - 2.days) do
      @grant = create_access_grant(@referral, grantee: @grantee, expires_at: ACCESS_GRANT_T0 - 1.day)
    end
  end
end

Given("a referral with a revoked access grant for external provider {string}") do |grantee|
  step "a referral with an unexpired access grant for external provider #{grantee.inspect}"
  Corvid::TenantContext.with_tenant(@grant_tenant) do
    travel_to(ACCESS_GRANT_T0) { @grant.revoke!(by: "staff_86_revoker") }
  end
end

Given("another referral has an access grant for external provider {string}") do |grantee|
  @other_referral = access_grant_referral_in(@grant_tenant, "other")
  Corvid::TenantContext.with_tenant(@grant_tenant) do
    travel_to(ACCESS_GRANT_T0) { create_access_grant(@other_referral, grantee: grantee, expires_at: ACCESS_GRANT_T0 + 30.days) }
  end
end

When("access is checked for that grantee before the grant expires") do
  Corvid::TenantContext.with_tenant(@grant_tenant) do
    travel_to(ACCESS_GRANT_T0 + 1.day) do
      @decision = Corvid::ReferralAccess.check(grantee_identifier: @grantee, prc_referral: @referral)
    end
  end
end

When("access is checked for external provider {string}") do |grantee|
  @grantee = grantee
  Corvid::TenantContext.with_tenant(@grant_tenant) do
    travel_to(ACCESS_GRANT_T0 + 1.day) do
      @decision = Corvid::ReferralAccess.check(grantee_identifier: grantee, prc_referral: @referral)
    end
  end
end

When("access is checked for that grantee at the current time") do
  Corvid::TenantContext.with_tenant(@grant_tenant) do
    travel_to(ACCESS_GRANT_T0) do
      @decision = Corvid::ReferralAccess.check(grantee_identifier: @grantee, prc_referral: @referral)
    end
  end
end

When("access is checked for that grantee before the grant would expire") do
  step "access is checked for that grantee before the grant expires"
end

When("access is checked for that grantee on the first referral") do
  step 'access is checked for external provider "ext_prov_86"'
end

When("access is checked with no grantee identifier") do
  Corvid::TenantContext.with_tenant(@grant_tenant) do
    travel_to(ACCESS_GRANT_T0 + 1.day) do
      @decision = Corvid::ReferralAccess.check(grantee_identifier: nil, prc_referral: @referral)
    end
  end
end

Then("access is permitted with status fields only") do
  assert @decision.permitted?
  assert_equal :granted, @decision.reason
  assert_equal Set.new(%i[referral_identifier status]), @decision.summary.keys.to_set
  assert_equal @referral.referral_identifier, @decision.summary[:referral_identifier]
  assert_equal @referral.status, @decision.summary[:status]
  %i[patient_identifier case authorization_number estimated_cost medical_priority].each do |key|
    refute @decision.summary.key?(key)
  end
end

Then("access is denied with reason {string}") do |phrase|
  refute @decision.permitted?
  assert_nil @decision.summary
  assert_equal denial_reason_for(phrase), @decision.reason
end
