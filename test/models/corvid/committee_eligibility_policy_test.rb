# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

class Corvid::CommitteeEligibilityPolicyTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT = "tnt_elig_policy"
  FACILITY = "fac_elig_policy"

  Policy = Corvid::CommitteeEligibilityPolicy

  # -- Constants --------------------------------------------------------------

  test "DEFAULT_THRESHOLD is 50_000 as BigDecimal" do
    assert_equal 50_000.to_d, Policy::DEFAULT_THRESHOLD
  end

  test "HIGH_PRIORITY_MINIMUM is 3" do
    assert_equal 3, Policy::HIGH_PRIORITY_MINIMUM
  end

  # -- site_threshold ---------------------------------------------------------

  test "site_threshold reads committee_threshold from adapter site params" do
    adapter = fake_adapter_with_site_params(committee_threshold: 10_000)
    assert_equal 10_000.to_d, Policy.site_threshold(adapter: adapter)
  end

  test "site_threshold defaults when adapter returns nil site params" do
    adapter = fake_adapter_with_site_params(nil)
    assert_equal Policy::DEFAULT_THRESHOLD, Policy.site_threshold(adapter: adapter)
  end

  test "site_threshold defaults when committee_threshold key absent" do
    adapter = fake_adapter_with_site_params({})
    assert_equal Policy::DEFAULT_THRESHOLD, Policy.site_threshold(adapter: adapter)
  end

  # -- over_threshold? --------------------------------------------------------

  test "over_threshold true when cost equals threshold" do
    policy = Policy.new(cost: 50_000, priority: nil, flagged: false, threshold: 50_000)
    assert policy.over_threshold?
  end

  test "over_threshold false when cost one cent below threshold" do
    policy = Policy.new(cost: 49_999.99, priority: nil, flagged: false, threshold: 50_000)
    refute policy.over_threshold?
  end

  test "over_threshold true when cost above threshold" do
    policy = Policy.new(cost: 50_000.01, priority: nil, flagged: false, threshold: 50_000)
    assert policy.over_threshold?
  end

  test "over_threshold false when cost nil" do
    policy = Policy.new(cost: nil, priority: nil, flagged: false, threshold: 50_000)
    refute policy.over_threshold?
  end

  test "over_threshold false when cost zero and threshold positive" do
    policy = Policy.new(cost: 0, priority: nil, flagged: false, threshold: 50_000)
    refute policy.over_threshold?
  end

  test "over_threshold accepts Money cost at threshold" do
    cost = Money.from_amount(50_000, "USD")
    policy = Policy.new(cost: cost, priority: nil, flagged: false, threshold: 50_000)
    assert policy.over_threshold?
  end

  test "over_threshold treats nil cost as zero and resolves the threshold callable" do
    called = false
    threshold = -> { called = true; 0 }
    policy = Policy.new(cost: nil, priority: nil, flagged: false, threshold: threshold)
    assert policy.over_threshold?
    assert called, "threshold callable must run when nil cost is coerced to zero"
  end

  test "over_threshold false for nil cost against a positive threshold" do
    policy = Policy.new(cost: nil, priority: nil, flagged: false, threshold: 50_000)
    refute policy.over_threshold?
  end

  test "over_threshold resolves threshold callable when cost present" do
    called = false
    threshold = -> { called = true; 10_000 }
    policy = Policy.new(cost: 10_000, priority: nil, flagged: false, threshold: threshold)
    assert policy.over_threshold?
    assert called
  end

  # -- high_priority? ---------------------------------------------------------

  test "high_priority true at minimum 3" do
    policy = Policy.new(cost: nil, priority: 3, flagged: false, threshold: 50_000)
    assert policy.high_priority?
  end

  test "high_priority true above minimum" do
    policy = Policy.new(cost: nil, priority: 4, flagged: false, threshold: 50_000)
    assert policy.high_priority?
  end

  test "high_priority false below minimum" do
    policy = Policy.new(cost: nil, priority: 2, flagged: false, threshold: 50_000)
    refute policy.high_priority?
  end

  test "high_priority false when priority nil" do
    policy = Policy.new(cost: nil, priority: nil, flagged: false, threshold: 50_000)
    refute policy.high_priority?
  end

  # -- flagged? ---------------------------------------------------------------

  test "flagged true when flagged truthy" do
    policy = Policy.new(cost: nil, priority: nil, flagged: true, threshold: 50_000)
    assert policy.flagged?
  end

  test "flagged false when flagged false" do
    policy = Policy.new(cost: nil, priority: nil, flagged: false, threshold: 50_000)
    refute policy.flagged?
  end

  test "flagged false when flagged nil" do
    policy = Policy.new(cost: nil, priority: nil, flagged: nil, threshold: 50_000)
    refute policy.flagged?
  end

  # -- required? --------------------------------------------------------------

  test "required true for over threshold alone" do
    policy = Policy.new(cost: 50_000, priority: 2, flagged: false, threshold: 50_000)
    assert policy.required?
  end

  test "required true for high priority alone" do
    policy = Policy.new(cost: 100, priority: 3, flagged: false, threshold: 50_000)
    assert policy.required?
  end

  test "required true for flagged alone" do
    policy = Policy.new(cost: 100, priority: 2, flagged: true, threshold: 50_000)
    assert policy.required?
  end

  test "required false when no path applies" do
    policy = Policy.new(cost: 100, priority: 2, flagged: false, threshold: 50_000)
    refute policy.required?
  end

  # -- Delegation (post-refactor) ---------------------------------------------

  test "budget service committee threshold constant matches policy default" do
    assert_equal Policy::DEFAULT_THRESHOLD, Corvid::BudgetAvailabilityService::COMMITTEE_REVIEW_THRESHOLD
  end

  test "prc referral committee threshold delegates to policy site threshold" do
    with_tenant(TENANT) do
      with_adapter_site_params(committee_threshold: 10_000) do
        referral = build_referral
        assert_equal Policy.site_threshold(adapter: Corvid.adapter), referral.committee_threshold
      end
    end
  end

  private

  def fake_adapter_with_site_params(site_params)
    adapter = Object.new
    adapter.define_singleton_method(:get_site_params) { site_params }
    adapter
  end

  def build_referral
    kase = create_case_record(patient_identifier: "pt_pol_#{SecureRandom.hex(3)}", facility_identifier: FACILITY)
    create_referral_record(kase: kase, referral_identifier: "rf_#{SecureRandom.hex(4)}", facility_identifier: FACILITY)
  end

  def with_adapter_site_params(site_params)
    original_get = Corvid.adapter.method(:get_site_params)
    Corvid.adapter.define_singleton_method(:get_site_params) { site_params }
    yield
  ensure
    Corvid.adapter.define_singleton_method(:get_site_params, original_get)
  end
end
