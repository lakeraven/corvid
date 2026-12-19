# frozen_string_literal: true

# Steps for features/referrals/referral_return_items.feature (corvid#1004).
# Synthetic identifiers only. Patient, sender and payer names in the Gherkin
# are display text held in step variables; none is written to a corvid
# column. Scenarios are not transaction-wrapped, so the rows a scenario writes
# are removed afterwards: the referral foreign keys would otherwise block the
# shared clean_corvid_tables! sweep.

RETURN_ITEM_STAFF = "staff_1004_1"
RETURN_ITEM_RECEIVED_STATUSES = %w[received accepted completed].freeze
RETURN_ITEM_REJECTION_PHRASES = {
  "wrong patient" => "wrong_patient",
  "illegible" => "illegible",
  "needs resend" => "needs_resend"
}.freeze

After("@referral_return_items") do
  Corvid::ReferralReturnItemEvent.unscoped.delete_all if Corvid.const_defined?(:ReferralReturnItemEvent, false)
  Corvid::ReferralReturnItem.unscoped.delete_all if Corvid.const_defined?(:ReferralReturnItem, false)
  Corvid::ReferralFulfilmentReport.unscoped.delete_all
end

def return_item_rejection_reason_for(phrase)
  RETURN_ITEM_REJECTION_PHRASES.fetch(phrase) { raise "unknown rejection phrase: #{phrase.inspect}" }
end

def return_item_clock
  @return_item_clock = (@return_item_clock || Time.utc(2026, 12, 1, 15)) + 1.minute
end

def return_items_on_referral(kind: nil)
  items = Corvid::ReferralFulfilment.return_items(Corvid::PrcReferral.find(@referral.id))
  kind ? items.select { |i| i.kind == kind } : items
end

def record_return_item(status:, kind: "order", **evidence)
  Corvid::ReferralReturnItems.record!(
    @referral, kind: kind, source_channel: "fax", status: status, occurred_at: return_item_clock,
               actor_identifier: RETURN_ITEM_STAFF, **evidence
  )
end

def record_matched_fax(token)
  @fax_token = token
  @item = record_return_item(
    status: "received", source_document_token: token, match_identifier_kinds: %w[name date_of_birth]
  )
end

Given("tenant {string} with a referral for patient {string} to {string}") do |tenant, patient, sender|
  @return_tenant = tenant
  @patient_display = patient
  @sender_display = sender
  Corvid::TenantContext.reset!
  Corvid::TenantContext.current_tenant_identifier = tenant
  kase = Corvid::Case.create!(patient_identifier: "pt_1004_river", facility_identifier: "fac_1004")
  @referral = Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_1004_a", facility_identifier: "fac_1004")
end

Given("the referral's fulfilment shows the visit was delivered") do
  Corvid::ReferralFulfilment.record_external_report!(
    @referral, source: "receiving_specialist", outcome: "delivered", reported_at: Time.utc(2026, 11, 30, 15)
  )
  @fulfilment_before = Corvid::ReferralFulfilment.status(@referral)
  assert_equal "delivered", @fulfilment_before
end

Given("a fax from {string} containing a lab order for {string}") do |_sender, _patient|
  @fax_token = "dc_01JF1004000000000000000FXA"
end

When("staff attach it to the referral and confirm the match by name and date of birth") do
  record_matched_fax(@fax_token)
end

# The payer is held in a step variable only: recording a return item takes no
# payer input, and the referral carries no PRC eligibility or authorization.
Given(/^the referral's payer is (.+)$/) do |payer|
  @payer_display = payer
  referral = Corvid::PrcReferral.find(@referral.id)
  assert_equal "draft", referral.status
  assert_nil referral.authorization_number
  assert_nil referral.eligibility_checklist
  assert_equal 0, Corvid::PrcEligibilityDecision.where(person_identifier: referral.case.patient_identifier).count
  assert_equal 0, Corvid::Determination.where(determinable: referral).count
end

Given("a fax with a lab order for {string} is matched to the referral by two identifiers") do |_patient|
  record_matched_fax("dc_01JF1004000000000000000FXB")
end

Given("the referral has a received order item") do
  record_matched_fax("dc_01JF1004000000000000000FXC")
end

When("the clinic front desk, the referral API and the patient status view are asked whether the order arrived") do
  @answers = {
    front_desk: Corvid::ReferralFulfilment.return_item_receipt(@referral, kind: "order"),
    referral_api: Corvid::ReferralFulfilment.return_item_receipt(@referral, kind: "order"),
    patient_status_view: Corvid::ReferralFulfilment.return_item_receipt(@referral, kind: "order")
  }
end

Then("all three answer {string} with the same received time") do |label|
  assert_equal 3, @answers.size
  tuples = @answers.values.map { |a| [ a.label, a.received?, a.received_at ] }
  assert_equal 1, tuples.uniq.size, tuples.inspect
  assert_equal [ label, true, Corvid::ReferralReturnItems.received_at(@item) ], tuples.first
  refute_nil tuples.first.last
end

Given("{string} reports that it faxed a lab order for the referral") do |_sender|
  @sender_notice = true
end

When("staff log it as expected") do
  @item = record_return_item(status: "expected")
end

Then("the referral has a return item of kind {string} with status {string}") do |kind, status|
  statuses = return_items_on_referral(kind: kind).map { |i| Corvid::ReferralReturnItems.status(i) }
  assert_includes statuses, status
end

Then("the referral has a return item of kind {string} with status {string} and the fax attached") do |kind, status|
  items = return_items_on_referral(kind: kind).select { |i| Corvid::ReferralReturnItems.status(i) == status }
  refute_empty items
  tokens = items.flat_map { |i| i.events.select { |e| e.status == "received" }.map(&:source_document_token) }
  assert_includes tokens, @fax_token
end

Then("the referral API answers {string}") do |label|
  answer = Corvid::ReferralFulfilment.return_item_receipt(@referral, kind: "order")
  assert_equal label, answer.label
  assert_equal(label == "received", answer.received?)
  assert_nil answer.received_at unless answer.received?
end

Given("a fax from {string} that names {string} but carries no second identifier") do |_sender, _patient|
  @fax_token = "dc_01JF1004000000000000000FXD"
end

When("staff try to mark it received on the referral") do
  @item ||= record_return_item(status: "expected")
  begin
    Corvid::ReferralReturnItems.transition!(
      @item, to: "received", occurred_at: return_item_clock, actor_identifier: RETURN_ITEM_STAFF,
             source_document_token: @fax_token, match_identifier_kinds: %w[name]
    )
  rescue ActiveRecord::RecordInvalid => e
    @receipt_error = e
  end
end

Then("the item stays {string}") do |status|
  refute_nil @receipt_error, "marking an unmatched fax received should have been refused"
  assert_equal status, Corvid::ReferralReturnItems.status(@item)
  assert_equal [ status ], @item.reload.events.map(&:status)
  assert_nil Corvid::ReferralReturnItems.received_at(@item)
end

Then("the referral API answers {string}, never {string}") do |expected_tail, forbidden|
  answer = Corvid::ReferralFulfilment.return_item_receipt(@referral, kind: "order")
  assert_equal false, answer.received?
  refute_equal forbidden, answer.label
  assert answer.label.end_with?(expected_tail), "label #{answer.label.inspect} should end with #{expected_tail.inspect}"
  assert_nil answer.received_at
end

Given("a fax whose order is for a different patient than the referral") do
  @fax_token = "dc_01JF1004000000000000000FXE"
end

When("staff reject it with reason {string}") do |phrase|
  @item = record_return_item(status: "rejected", rejection_reason: return_item_rejection_reason_for(phrase))
end

Then("no return item on the referral shows {string}") do |status|
  items = return_items_on_referral
  refute_empty items
  items.each { |i| refute_equal status, Corvid::ReferralReturnItems.status(i) }
  refute Corvid::ReferralFulfilment.return_item_receipt(@referral, kind: "order").received?
  tokens = items.flat_map { |i| i.events.map(&:source_document_token) }.compact
  refute_includes tokens, @fax_token
  assert_equal @fulfilment_before, Corvid::ReferralFulfilment.status(@referral)
end

Then("the rejection reason {string} is recorded") do |phrase|
  rejected = @item.reload.events.select { |e| e.status == "rejected" }
  assert_equal [ return_item_rejection_reason_for(phrase) ], rejected.map(&:rejection_reason)
end
