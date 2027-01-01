# frozen_string_literal: true

# Steps for features/provider_portal_referrals.feature (corvid#1274).
# Synthetic identifiers only.

After("@provider_portal_referrals") do
  if Corvid.const_defined?(:ProviderPortalEvent, false)
    Corvid::ProviderPortalEvent.unscoped.delete_all
  end
  if Corvid.const_defined?(:ReferralAddress, false)
    Corvid::ReferralAddress.unscoped.delete_all
  end
end

PORTAL_TENANT = "tnt_test"
PORTAL_FACILITY = "fac_pp_cuke"
PORTAL_USER = "portal.user.cuke"

def provider_portal_authorized_referral!(identifier)
  kase = Corvid::Case.create!(patient_identifier: "pt_cuke_#{identifier}", facility_identifier: PORTAL_FACILITY)
  Corvid::PrcReferral.create!(
    case: kase,
    referral_identifier: identifier,
    facility_identifier: PORTAL_FACILITY,
    status: "authorized"
  )
end

def provider_portal_network_provider!(practitioner_identifier)
  Corvid::NetworkProvider.create!(practitioner_identifier: practitioner_identifier)
end

def provider_portal_address!(referral, network_provider)
  Corvid::ProviderPortal::Addressing.address!(
    tenant: PORTAL_TENANT,
    referral: referral,
    network_provider: network_provider
  )
end

def provider_portal_service(network_provider)
  Corvid::ProviderPortal::Referrals.new(
    tenant: PORTAL_TENANT,
    network_provider_id: network_provider.id,
    user_identifier: PORTAL_USER
  )
end

Given("referrals addressed to organisations {string} and {string}") do |org_a_label, org_b_label|
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = PORTAL_TENANT
  @portal_orgs = {}
  @portal_referrals = {}
  Corvid::TenantContext.with_tenant(PORTAL_TENANT) do
    @portal_orgs[org_a_label] = provider_portal_network_provider!(org_a_label)
    @portal_orgs[org_b_label] = provider_portal_network_provider!(org_b_label)
    @portal_referrals[org_a_label] = provider_portal_authorized_referral!("rf_cuke_#{org_a_label}")
    @portal_referrals[org_b_label] = provider_portal_authorized_referral!("rf_cuke_#{org_b_label}")
    provider_portal_address!(@portal_referrals[org_a_label], @portal_orgs[org_a_label])
    provider_portal_address!(@portal_referrals[org_b_label], @portal_orgs[org_b_label])
  end
end

When("{string} lists its referrals") do |org_label|
  Corvid::TenantContext.with_tenant(PORTAL_TENANT) do
    @portal_list = provider_portal_service(@portal_orgs.fetch(org_label)).list
  end
end

Then("only {string} referrals are listed") do |org_label|
  expected_id = @portal_referrals.fetch(org_label).referral_identifier
  listed_ids = @portal_list.map(&:referral_identifier)
  assert_equal [ expected_id ], listed_ids.sort
end

When("{string} records a referral as seen on {int}-{int}-{int}") do |org_label, year, month, day|
  travel_to Time.utc(year, month, day + 1, 12, 0, 0)
  seen_on = Date.new(year, month, day)
  referral = @portal_referrals.fetch(org_label)
  Corvid::TenantContext.with_tenant(PORTAL_TENANT) do
    @portal_seen_view = provider_portal_service(@portal_orgs.fetch(org_label)).record_seen(referral.id, on: seen_on)
    @portal_seen_referral = referral
  end
end

Then("a fulfilment report {string} from the receiving specialist is recorded") do |outcome|
  referral = @portal_seen_referral
  report = Corvid::ReferralFulfilment.latest_report(referral)
  assert report, "expected a fulfilment report"
  assert_equal "receiving_specialist", report.source
  assert_equal outcome, report.outcome
  assert_equal outcome, @portal_seen_view.fulfilment_status
end

When("{string} opens a referral addressed to {string}") do |viewer_org, owner_org|
  referral = @portal_referrals.fetch(owner_org)
  Corvid::TenantContext.with_tenant(PORTAL_TENANT) do
    @portal_error = assert_raises(Corvid::ProviderPortal::NotFound) do
      provider_portal_service(@portal_orgs.fetch(viewer_org)).show(referral.id)
    end
  end
end

Then("the answer is not found") do
  assert_instance_of Corvid::ProviderPortal::NotFound, @portal_error
end
