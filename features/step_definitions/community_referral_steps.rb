# frozen_string_literal: true

# Steps for features/community_referral_lifecycle.feature (corvid#411).

After("@community_referral") do
  Corvid::CommunityReferralTransition.unscoped.delete_all if Corvid.const_defined?(:CommunityReferralTransition, false)
  Corvid::CommunityReferral.unscoped.delete_all if Corvid.const_defined?(:CommunityReferral, false)
end

Given("tenant {string} has an initiated community referral {string}") do |tenant, referral_id|
  @tenant = tenant
  @referral_id = referral_id
  Corvid::TenantContext.with_tenant(tenant) do
    @referral = Corvid::CommunityReferral.initiate!(
      referral_identifier: referral_id,
      patient_identifier: "pt_411_a",
      receiving_organization_identifier: "org_411_a",
      actor_identifier: "staff_411_1",
      facility_identifier: "fac_411",
      occurred_at: Time.utc(2026, 3, 2, 15, 0, 0)
    )
  end
end

When("staff transition the referral to {string} at {string}") do |status, iso|
  at = Time.iso8601(iso)
  Corvid::TenantContext.with_tenant(@tenant) do
    extras = transition_reason_for(status)
    @referral.transition!(status, actor_identifier: "staff_411_1", occurred_at: at, **extras)
    @referral.reload
  end
end

When("staff attempt to transition the referral to {string} at {string}") do |status, iso|
  at = Time.iso8601(iso)
  @transition_error = nil
  Corvid::TenantContext.with_tenant(@tenant) do
    @referral.reload
    @status_before = @referral.status
    @history_before = @referral.transitions.count
    begin
      @referral.transition!(status, actor_identifier: "staff_411_1", occurred_at: at)
    rescue Corvid::CommunityReferral::TransitionNotAllowed, ActiveRecord::RecordInvalid => e
      @transition_error = e
    end
  end
end

Then("the referral status is {string}") do |status|
  Corvid::TenantContext.with_tenant(@tenant) do
    assert_equal status, @referral.reload.status
  end
end

Then("the transition is refused") do
  assert @transition_error, "expected a refused transition"
end

Then("the referral has {int} history row") do |count|
  Corvid::TenantContext.with_tenant(@tenant) do
    assert_equal count, @referral.reload.transitions.count
  end
end

Then("the referral has {int} history rows in order") do |count|
  Corvid::TenantContext.with_tenant(@tenant) do
    rows = @referral.reload.transitions.order(:sequence).pluck(:sequence, :to_status)
    assert_equal count, rows.size
    assert_equal rows.map(&:first), (1..count).to_a
  end
end

def transition_reason_for(status)
  case status
  when "declined" then { reason_code: "client_declined" }
  when "unable_to_reach" then { reason_code: "no_contact_after_attempts" }
  else {}
  end
end
