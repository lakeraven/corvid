# frozen_string_literal: true

require_relative "../../test/support/delegating_adapter"

class DeferredReviewQueueFeatureAdapter < DelegatingAdapter
  attr_accessor :budget_summary

  def initialize(inner, summary: nil)
    super(inner)
    @budget_summary = summary
  end

  def get_budget_summary(facility_identifier: nil)
    @last_facility_identifier = facility_identifier
    @budget_summary
  end

  attr_reader :last_facility_identifier
end

def deferred_review_queue_adapter(summary)
  DeferredReviewQueueFeatureAdapter.new(Corvid.adapter, summary: summary)
end

def deferred_review_queue_service(adapter: Corvid.adapter)
  Corvid::DeferredReviewQueue.new(
    tenant: @tenant,
    facility: @facility,
    adapter: adapter
  )
end

def create_deferred_referral_row(referral_identifier:, medical_priority:, estimated_cost_dollars:, currency_iso: "USD")
  cost_cents = (BigDecimal(estimated_cost_dollars.to_s) * 100).to_i
  referral = Corvid::PrcReferral.create!(
    case: @case,
    referral_identifier: referral_identifier,
    facility_identifier: @facility,
    status: "deferred",
    medical_priority: medical_priority,
    estimated_cost_cents: cost_cents,
    currency_iso: currency_iso
  )
  Corvid::Determination.create!(
    determinable: referral,
    decision_method: "staff_review",
    outcome: "deferred",
    determined_by_identifier: "staff_syn_drvq",
    determined_at: Time.current
  )
  referral
end

Given("deferred referrals on fund {string}: priority {int} for {float} and priority {int} for {float}") do |_fund, pri_a, cost_a, pri_b, cost_b|
  @case ||= Corvid::Case.create!(
    patient_identifier: "pt_drvq_pair",
    facility_identifier: @facility
  )
  @deferred_referrals = [
    create_deferred_referral_row(
      referral_identifier: "rf_drvq_p#{pri_a}_#{SecureRandom.hex(3)}",
      medical_priority: pri_a,
      estimated_cost_dollars: cost_a
    ),
    create_deferred_referral_row(
      referral_identifier: "rf_drvq_p#{pri_b}_#{SecureRandom.hex(3)}",
      medical_priority: pri_b,
      estimated_cost_dollars: cost_b
    )
  ]
  @priority_one_referral = @deferred_referrals.find { |r| r.medical_priority == 1 }
  @priority_two_referral = @deferred_referrals.find { |r| r.medical_priority == 2 }
end

When("{float} is deobligated on {string}") do |amount, fund|
  @facility = fund
  summary = {
    total_budget: 500_000.0,
    remaining: amount.to_f,
    obligated: 499_000.0
  }
  adapter = deferred_review_queue_adapter(summary)
  @queue_result = deferred_review_queue_service(adapter: adapter).produce
end

Then("the review queue lists the priority 1 referral first") do
  assert_equal :produced, @queue_result.status
  assert @queue_result.entries.any?, "expected at least one queue entry"
  assert_equal @priority_one_referral.id, @queue_result.entries.first.referral.id
end

When("the review queue is produced") do
  unless @queue_adapter
    summary = {
      total_budget: 100_000.0,
      remaining: 50_000.0,
      obligated: 50_000.0
    }
    @queue_adapter = deferred_review_queue_adapter(summary)
  end
  @referral_statuses_before ||= Corvid::PrcReferral.pluck(:id, :status).to_h
  @queue_result = deferred_review_queue_service(adapter: @queue_adapter).produce
end

Then("no referral changes status") do
  after = Corvid::PrcReferral.pluck(:id, :status).to_h
  assert_equal @referral_statuses_before, after
end

Given("a deferred referral with no medical priority") do
  @case ||= Corvid::Case.create!(
    patient_identifier: "pt_drvq_nopri",
    facility_identifier: @facility
  )
  @deferred_with_priority = create_deferred_referral_row(
    referral_identifier: "rf_drvq_pri1_#{SecureRandom.hex(3)}",
    medical_priority: 1,
    estimated_cost_dollars: 100.0
  )
  @deferred_without_priority = Corvid::PrcReferral.create!(
    case: @case,
    referral_identifier: "rf_drvq_nopri_#{SecureRandom.hex(3)}",
    facility_identifier: @facility,
    status: "deferred",
    medical_priority: nil,
    estimated_cost_cents: 5_000,
    currency_iso: "USD"
  )
  Corvid::Determination.create!(
    determinable: @deferred_without_priority,
    decision_method: "staff_review",
    outcome: "deferred",
    determined_by_identifier: "staff_syn_drvq",
    determined_at: Time.current
  )
end

Then('it is listed last with reason {string}') do |human_reason|
  assert_equal :produced, @queue_result.status
  last_entry = @queue_result.entries.last
  assert_equal @deferred_without_priority.id, last_entry.referral.id
  expected_code = human_reason.parameterize(separator: "_")
  assert_equal expected_code, last_entry.reason
end
