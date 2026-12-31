# frozen_string_literal: true

# Steps for features/prc/referral_follow_up.feature (corvid#1202).
# Synthetic identifiers only.

FOLLOW_UP_OUTCOME_PHRASES = {
  "reached" => "reached",
  "not reached" => "not_reached",
  "declined" => "declined"
}.freeze

After("@referral_follow_up") do
  Corvid::ReferralFollowUp.unscoped.delete_all if Corvid.const_defined?(:ReferralFollowUp)
end

def follow_up_outcome_for(phrase)
  FOLLOW_UP_OUTCOME_PHRASES.fetch(phrase) { raise "unknown follow-up outcome phrase: #{phrase.inspect}" }
end

def follow_up_referral_in(tenant, cancelled: false)
  Corvid::TenantContext.with_tenant(tenant) do
    kase = Corvid::Case.create!(patient_identifier: "pt_1202_#{tenant}", facility_identifier: "fac_1202")
    referral = Corvid::PrcReferral.create!(
      case: kase, referral_identifier: "ref-001", facility_identifier: "fac_1202"
    )
    referral.cancel! if cancelled
    referral
  end
end

def capture_referral_snapshot(referral)
  referral.reload
  {
    status: referral.status,
    fulfilment: Corvid::ReferralFulfilment.status(referral),
    updated_at: referral.updated_at,
    fulfilment_reports: Corvid::ReferralFulfilmentReport.where(prc_referral_id: referral.id).count
  }
end

Given("a PRC referral with no follow-ups") do
  @follow_up_tenant = "tnt_1202"
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = @follow_up_tenant
  @referral = follow_up_referral_in(@follow_up_tenant)
  @snapshot_before = capture_referral_snapshot(@referral)
end

Given("a cancelled PRC referral with no follow-ups") do
  @follow_up_tenant = "tnt_1202"
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = @follow_up_tenant
  @referral = follow_up_referral_in(@follow_up_tenant, cancelled: true)
  @snapshot_before = capture_referral_snapshot(@referral)
  assert_equal "cancelled", @referral.status
end

When("staff record a confirmed {string} portal follow-up with appointment {word}") do |outcome, iso_date|
  Corvid::TenantContext.with_tenant(@follow_up_tenant) do
    @follow_up = Corvid::ReferralFollowUp.create!(
      prc_referral: @referral, contacted_on: Date.new(2001, 3, 17), channel: "portal",
      outcome: follow_up_outcome_for(outcome), appointment_on: Date.iso8601(iso_date),
      confirmed_by_identifier: "staff-tok-1"
    )
  end
end

When("staff record a confirmed {string} staff call follow-up contacted on {word}") do |outcome, iso_date|
  Corvid::TenantContext.with_tenant(@follow_up_tenant) do
    @follow_up = Corvid::ReferralFollowUp.create!(
      prc_referral: @referral, contacted_on: Date.iso8601(iso_date), channel: "staff_call",
      outcome: follow_up_outcome_for(outcome), confirmed_by_identifier: "staff-tok-1"
    )
  end
end

When("an outreach_app follow-up is recorded with no confirming person") do
  Corvid::TenantContext.with_tenant(@follow_up_tenant) do
    @follow_up = Corvid::ReferralFollowUp.new(
      prc_referral: @referral, contacted_on: Date.new(2001, 3, 17), channel: "outreach_app",
      outcome: "not_reached", confirmed_by_identifier: nil
    )
    @follow_up_saved = @follow_up.save
  end
end

Then("one referral follow-up is saved for the referral") do
  Corvid::TenantContext.with_tenant(@follow_up_tenant) do
    referral = Corvid::PrcReferral.find(@referral.id)
    assert_equal 1, referral.referral_follow_ups.count
    assert @follow_up.persisted?
  end
end

Then("no referral follow-up is saved") do
  assert_equal false, @follow_up_saved
  assert @follow_up.errors[:confirmed_by_identifier].any?
  Corvid::TenantContext.with_tenant(@follow_up_tenant) do
    assert_equal 0, Corvid::ReferralFollowUp.count
  end
end

Then("the referral status and fulfilment are unchanged by the follow-up") do
  Corvid::TenantContext.with_tenant(@follow_up_tenant) do
    after = capture_referral_snapshot(Corvid::PrcReferral.find(@referral.id))
    assert_equal @snapshot_before[:status], after[:status]
    assert_equal @snapshot_before[:fulfilment], after[:fulfilment]
    assert_equal @snapshot_before[:updated_at], after[:updated_at]
    assert_equal @snapshot_before[:fulfilment_reports], after[:fulfilment_reports]
  end
end

Then("the referral status is cancelled") do
  Corvid::TenantContext.with_tenant(@follow_up_tenant) do
    assert_equal "cancelled", Corvid::PrcReferral.find(@referral.id).status
  end
end
