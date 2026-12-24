# frozen_string_literal: true

require "test_helper"
require_relative "../../support/delegating_adapter"

# Regressions from the #490 review: an offer must describe what staff were
# shown, and a balance that cannot be trusted or is off by float noise must
# not decide what is listed.
class Corvid::DeferredReviewQueueHardeningTest < ActiveSupport::TestCase
  TENANT = "tnt_drvq_hard"

  class SummaryAdapter < DelegatingAdapter
    attr_accessor :summary, :open_transactions_at_read

    def initialize(summary)
      super(Corvid::Adapters::MockAdapter.new)
      @summary = summary
    end

    def get_budget_summary(facility_identifier: nil)
      @open_transactions_at_read = Corvid::PrcReferral.connection.open_transactions
      @summary
    end
  end

  setup do
    Corvid::TenantContext.reset!
    Corvid::TenantContext.current_tenant_identifier = TENANT
    @adapter = SummaryAdapter.new(total_budget: 100_000, remaining: 1_000)
  end

  teardown { Corvid::TenantContext.reset! }

  test "a changed cost or priority gets a new offer and the old one cannot be decided" do
    referral = deferred_referral
    old = queue.produce.entries.sole.offer

    { estimated_cost_cents: 90_000, medical_priority: 3 }.each do |column, value|
      referral.update!(column => value)
      assert_raises(Corvid::DeferredReviewQueue::StaleOfferError) { decide(queue, old) }

      fresh = queue.produce.entries.sole.offer
      refute_equal old.id, fresh.id
      assert_equal value, fresh.public_send(column)
      assert_raises(Corvid::DeferredReviewQueue::StaleOfferError) { decide(queue, old) }
      old = fresh
    end
    assert decide(queue, old).persisted?
  end

  test "each fund scope has its own offer carrying its own balance" do
    deferred_referral
    @adapter.summary = { total_budget: 100_000, remaining: 50_000 }
    wide = queue(nil).produce.entries.sole.offer

    @adapter.summary = { total_budget: 100_000, remaining: 1_000 }
    scoped = queue("F-01").produce.entries.sole.offer

    refute_equal wide.id, scoped.id
    assert_equal "F-01", scoped.fund_identifier
    assert_nil wide.fund_identifier
    assert_equal 100_000, scoped.balance_cents
    assert_equal scoped.id, queue("F-01").produce.entries.sole.offer.id
    assert_equal wide.id, queue(nil).produce.entries.sole.offer.id
  end

  test "a referral moved to another facility can be offered and decided there" do
    referral = deferred_referral
    old = queue("F-01").produce.entries.sole.offer
    referral.update!(facility_identifier: "F-02")

    assert_raises(Corvid::DeferredReviewQueue::StaleOfferError) { decide(queue("F-02"), old) }
    fresh = queue("F-02").produce.entries.sole.offer
    assert_equal "F-02", fresh.facility_identifier
    assert decide(queue("F-02"), fresh).persisted?
  end

  test "float noise below the exact cent does not drop a referral that fits" do
    deferred_referral(estimated_cost_cents: 20)
    @adapter.summary = { total_budget: 100.0, remaining: 0.3 - 0.1 }

    assert_equal 20, queue.produce.entries.sole.offer.balance_cents
  end

  test "a balance a cent short stays short" do
    deferred_referral(estimated_cost_cents: 20)
    @adapter.summary = { total_budget: 100.0, remaining: 0.19 }

    assert_empty queue.produce.entries
  end

  test "a remaining balance above the total is unknown" do
    deferred_referral
    @adapter.summary = { total_budget: 1_000, remaining: 1_001 }

    assert_equal :balance_unknown, queue.produce.status
  end

  test "the balance is read inside the transaction that locks the referrals" do
    deferred_referral
    outside = Corvid::PrcReferral.connection.open_transactions
    queue.produce

    assert_operator @adapter.open_transactions_at_read, :>, outside
  end

  test "a referral with an offer refuses destroy without raising" do
    referral = deferred_referral
    queue.produce

    assert_not referral.destroy
    assert Corvid::PrcReferral.exists?(referral.id)
  end

  private

  def queue(facility = nil)
    Corvid::DeferredReviewQueue.new(tenant: TENANT, facility: facility, adapter: @adapter)
  end

  def decide(service, offer)
    service.record_outcome!(offer, outcome: "keep_deferred", decided_by_identifier: "staff_syn_drvq")
  end

  def deferred_referral(estimated_cost_cents: 10_000)
    kase = Corvid::Case.create!(patient_identifier: "pt_drvq_hard", facility_identifier: "F-01")
    Corvid::PrcReferral.create!(case: kase, referral_identifier: "rf_drvq_hard", facility_identifier: "F-01",
      status: "deferred", medical_priority: 1, estimated_cost_cents: estimated_cost_cents)
  end
end
