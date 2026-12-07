# frozen_string_literal: true

# Steps for features/prc/referral_contact_attempts.feature (corvid#976).
# Synthetic identifiers only. Scenarios are not transaction-wrapped, so the
# attempts a scenario writes are removed afterwards: the referral foreign key
# would otherwise block the shared clean_corvid_tables! sweep.

CONTACT_ATTEMPT_OUTCOME_PHRASES = {
  "reached" => "reached",
  "reached and declined" => "reached_declined",
  "not reached" => "not_reached",
  "wrong number" => "wrong_number"
}.freeze

After("@referral_contact_attempts") do
  Corvid::ReferralContactAttempt.unscoped.delete_all
end

def contact_attempt_outcome_for(phrase)
  CONTACT_ATTEMPT_OUTCOME_PHRASES.fetch(phrase) { raise "unknown outcome phrase: #{phrase.inspect}" }
end

def contact_attempt_referral_in(tenant)
  Corvid::TenantContext.with_tenant(tenant) do
    kase = Corvid::Case.create!(patient_identifier: "pt_976_#{tenant}", facility_identifier: "fac_976")
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_976_#{tenant}", facility_identifier: "fac_976")
  end
end

def record_contact_attempt(outcome:, at:, channel: "phone", staff: "staff_976_1", **extra)
  Corvid::ReferralContactAttempt.create!(
    { prc_referral: @referral, facility_identifier: "fac_976", attempted_at: at, channel: channel,
      outcome: outcome, confirmed_by_identifier: staff }.merge(extra)
  )
end

Given("a referral with no contact attempts") do
  @contact_tenant = "tnt_976"
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = @contact_tenant
  @referral = contact_attempt_referral_in(@contact_tenant)
  @status_before = @referral.status
  @fulfilment_before = Corvid::ReferralFulfilment.status(@referral)
end

Given("a referral with one {string} contact attempt") do |outcome|
  step "a referral with no contact attempts"
  @first_attempt = record_contact_attempt(outcome: contact_attempt_outcome_for(outcome), at: Time.utc(2026, 3, 2, 15))
  @first_attempt_snapshot = @first_attempt.reload.attributes
end

Given("a referral in tenant {string} with one contact attempt") do |tenant|
  @contact_tenant = tenant
  @referral = contact_attempt_referral_in(tenant)
  Corvid::TenantContext.with_tenant(tenant) do
    record_contact_attempt(outcome: "not_reached", at: Time.utc(2026, 3, 2, 15))
  end
end

When("staff record three {string} phone attempts") do |outcome|
  3.times do |i|
    Corvid::TenantContext.with_tenant(@contact_tenant) do
      record_contact_attempt(outcome: contact_attempt_outcome_for(outcome), at: Time.utc(2026, 3, 2 + i, 15))
    end
  end
end

When("a contact attempt is recorded with no staff identifier") do
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    @attempt = Corvid::ReferralContactAttempt.new(
      prc_referral: @referral, attempted_at: Time.utc(2026, 3, 2, 15), channel: "phone",
      outcome: "not_reached", confirmed_by_identifier: nil
    )
    @saved = @attempt.save
  end
end

When("staff record a {string} contact attempt correcting it") do |outcome|
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    @correction = record_contact_attempt(
      outcome: contact_attempt_outcome_for(outcome), at: Time.utc(2026, 3, 2, 16), corrects_attempt: @first_attempt
    )
  end
end

When("staff record a {string} contact attempt correcting it, dated before it") do |outcome|
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    @correction = record_contact_attempt(
      outcome: contact_attempt_outcome_for(outcome), at: @first_attempt.attempted_at - 1.hour,
      corrects_attempt: @first_attempt
    )
  end
end

When("the contact attempt is updated or destroyed") do
  @refusals = []
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    attempt = Corvid::ReferralContactAttempt.find(@first_attempt.id)
    attempt.outcome = "reached"
    @refusals << begin
      attempt.save == false
    rescue ActiveRecord::ActiveRecordError
      true
    end
    @refusals << begin
      attempt.destroy == false
    rescue ActiveRecord::ActiveRecordError
      true
    end
  end
end

When("contact attempts are listed in tenant {string}") do |tenant|
  Corvid::TenantContext.with_tenant(tenant) { @listed = Corvid::ReferralContactAttempt.all.to_a }
end

Then("the referral shows {int} contact attempts, latest outcome {string}") do |count, outcome|
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    referral = Corvid::PrcReferral.find(@referral.id)
    assert_equal count, referral.contact_attempt_count
    assert_equal contact_attempt_outcome_for(outcome), referral.latest_contact_outcome
  end
end

Then("the contact attempts are listed oldest first") do
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    times = Corvid::PrcReferral.find(@referral.id).contact_attempts.chronological.pluck(:attempted_at)
    assert_equal 3, times.size
    assert_equal times.sort, times
  end
end

Then("the referral status is unchanged by the contact attempts") do
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    referral = Corvid::PrcReferral.find(@referral.id)
    assert_equal @status_before, referral.status
    assert_equal @fulfilment_before, Corvid::ReferralFulfilment.status(referral)
  end
end

Then("no contact attempt is saved") do
  assert_equal false, @saved
  assert @attempt.errors[:confirmed_by_identifier].any?
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    assert_equal 0, Corvid::ReferralContactAttempt.count
  end
end

Then("the first contact attempt is unchanged") do
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    assert_equal @first_attempt_snapshot, Corvid::ReferralContactAttempt.find(@first_attempt.id).attributes
  end
end

Then("the correction names the first contact attempt") do
  Corvid::TenantContext.with_tenant(@contact_tenant) do
    assert_equal @first_attempt.id, Corvid::ReferralContactAttempt.find(@correction.id).corrects_attempt_id
  end
end

Then("the contact attempt change is refused") do
  assert_equal [ true, true ], @refusals
end

Then("no contact attempts are returned") do
  assert_empty @listed
end
