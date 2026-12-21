# frozen_string_literal: true

require "test_helper"
require_relative "../../support/case_referral_builders"

class Corvid::CommitteeEligibilityCharacterizationTest < ActiveSupport::TestCase
  include CaseReferralBuilders
  TENANT = "tnt_elig_char"
  FACILITY = "fac_elig_char"

  setup do
    @budget_adapter = Corvid::Adapters::MockAdapter.new
  end

  # -- PrcReferral#requires_committee? --------------------------------------

  test "prc referral cost at default threshold requires committee" do
    with_tenant(TENANT) { assert build_referral(estimated_cost: 50_000).requires_committee? }
  end

  test "prc referral cost just below default threshold does not require committee" do
    with_tenant(TENANT) { refute build_referral(estimated_cost: 49_999.99).requires_committee? }
  end

  test "prc referral cost above default threshold requires committee" do
    with_tenant(TENANT) { assert build_referral(estimated_cost: 50_000.01).requires_committee? }
  end

  test "prc referral nil cost does not require committee from cost alone" do
    with_tenant(TENANT) { refute build_referral(estimated_cost: nil).requires_committee? }
  end

  test "prc referral zero cost does not require committee from cost alone" do
    with_tenant(TENANT) { refute build_referral(estimated_cost: 0).requires_committee? }
  end

  test "prc referral priority 3 requires committee" do
    with_tenant(TENANT) { assert build_referral(estimated_cost: 100, medical_priority: 3).requires_committee? }
  end

  test "prc referral priority 2 does not require committee" do
    with_tenant(TENANT) { refute build_referral(estimated_cost: 100, medical_priority: 2).requires_committee? }
  end

  test "prc referral nil priority does not require committee when cost is low" do
    with_tenant(TENANT) { refute build_referral(estimated_cost: 100, medical_priority: nil).requires_committee? }
  end

  test "prc referral flagged requires committee regardless of cost" do
    with_tenant(TENANT) { assert build_referral(estimated_cost: 100, flagged_for_review: true).requires_committee? }
  end

  test "prc referral site param threshold moves cost boundary" do
    with_tenant(TENANT) do
      with_adapter_site_params(committee_threshold: 10_000) do
        refute build_referral(estimated_cost: 9_999.99).requires_committee?
        assert build_referral(estimated_cost: 10_000).requires_committee?
      end
    end
  end

  test "prc referral nil cost requires committee when site threshold is zero" do
    with_tenant(TENANT) do
      with_adapter_site_params(committee_threshold: 0) do
        assert build_referral(estimated_cost: nil).requires_committee?
      end
    end
  end

  test "prc referral nil cost requires committee when site threshold is not a number" do
    with_tenant(TENANT) do
      with_adapter_site_params(committee_threshold: "not-a-number") do
        assert build_referral(estimated_cost: nil).requires_committee?
      end
    end
  end

  test "prc referral site threshold that is not a number sends any cost to committee" do
    with_tenant(TENANT) do
      with_adapter_site_params(committee_threshold: "not-a-number") do
        assert build_referral(estimated_cost: 100).requires_committee?
      end
    end
  end

  test "prc referral uses service request estimated cost over referral estimated cost" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 75_000)
      sr = Object.new
      sr.define_singleton_method(:estimated_cost) { 5_000 }
      referral.define_singleton_method(:service_request) { sr }
      refute referral.requires_committee?
    end
  end

  test "prc referral service request cost above threshold requires committee" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 100)
      sr = Object.new
      sr.define_singleton_method(:estimated_cost) { 60_000 }
      referral.define_singleton_method(:service_request) { sr }
      assert referral.requires_committee?
    end
  end

  # -- CommitteeReview.requires_committee_review? -----------------------------

  test "committee review class method cost at threshold requires committee" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 50_000)
      assert Corvid::CommitteeReview.requires_committee_review?(referral)
    end
  end

  test "committee review class method cost below threshold does not require committee" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 49_999.99)
      refute Corvid::CommitteeReview.requires_committee_review?(referral)
    end
  end

  test "committee review class method nil referral cost is treated as zero" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: nil)
      refute Corvid::CommitteeReview.requires_committee_review?(referral)
    end
  end

  test "committee review nil cost requires committee when site threshold is zero" do
    with_tenant(TENANT) do
      with_adapter_site_params(committee_threshold: 0) do
        referral = build_referral(estimated_cost: nil)
        assert Corvid::CommitteeReview.requires_committee_review?(referral)
      end
    end
  end

  test "committee review class method priority 3 requires committee" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 100, medical_priority: 3)
      assert Corvid::CommitteeReview.requires_committee_review?(referral)
    end
  end

  test "committee review class method priority 2 does not require committee" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 100, medical_priority: 2)
      refute Corvid::CommitteeReview.requires_committee_review?(referral)
    end
  end

  test "committee review class method flagged referral requires committee" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 100, flagged_for_review: true)
      assert Corvid::CommitteeReview.requires_committee_review?(referral)
    end
  end

  test "committee review honours referral committee threshold from site params" do
    with_tenant(TENANT) do
      with_adapter_site_params(committee_threshold: 10_000) do
        referral = build_referral(estimated_cost: 10_000)
        assert Corvid::CommitteeReview.requires_committee_review?(referral)
        referral_low = build_referral(estimated_cost: 9_999)
        refute Corvid::CommitteeReview.requires_committee_review?(referral_low)
      end
    end
  end

  test "committee review plain struct without threshold or flag uses default threshold" do
    referral = Struct.new(:estimated_cost, :medical_priority).new(49_999, nil)
    refute Corvid::CommitteeReview.requires_committee_review?(referral)
    at_threshold = Struct.new(:estimated_cost, :medical_priority).new(50_000, nil)
    assert Corvid::CommitteeReview.requires_committee_review?(at_threshold)
  end

  test "committee review plain struct nil estimated cost is treated as zero" do
    referral = Struct.new(:estimated_cost, :medical_priority).new(nil, nil)
    refute Corvid::CommitteeReview.requires_committee_review?(referral)
  end

  test "committee review struct without flagged_for_review ignores flag attribute" do
    referral = Struct.new(:estimated_cost, :medical_priority, :flagged_for_review).new(100, nil, true)
    refute Corvid::CommitteeReview.requires_committee_review?(referral)
  end

  test "committee review ignores service request cost uses referral estimated cost only" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 75_000)
      sr = Object.new
      sr.define_singleton_method(:estimated_cost) { 5_000 }
      referral.define_singleton_method(:service_request) { sr }
      assert Corvid::CommitteeReview.requires_committee_review?(referral)
    end
  end

  # -- BudgetAvailabilityService#check --------------------------------------

  test "budget check cost at COMMITTEE_REVIEW_THRESHOLD requires committee review" do
    with_tenant(TENANT) do
      threshold = Corvid::BudgetAvailabilityService::COMMITTEE_REVIEW_THRESHOLD
      referral = build_referral(estimated_cost: threshold)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @budget_adapter)
      assert result.requires_committee_review?
    end
  end

  test "budget check cost just below COMMITTEE_REVIEW_THRESHOLD does not require committee review" do
    with_tenant(TENANT) do
      threshold = Corvid::BudgetAvailabilityService::COMMITTEE_REVIEW_THRESHOLD
      referral = build_referral(estimated_cost: threshold - 0.01)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @budget_adapter)
      refute result.requires_committee_review?
    end
  end

  test "budget check nil cost does not require committee review" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: nil)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @budget_adapter)
      refute result.requires_committee_review?
    end
  end

  test "budget check ignores site param committee threshold" do
    with_tenant(TENANT) do
      with_adapter_site_params(committee_threshold: 10_000) do
        referral = build_referral(estimated_cost: 20_000)
        result = Corvid::BudgetAvailabilityService.check(referral, adapter: @budget_adapter)
        refute result.requires_committee_review?
      end
    end
  end

  test "budget check ignores high medical priority" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 100, medical_priority: 3)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @budget_adapter)
      refute result.requires_committee_review?
    end
  end

  test "budget check ignores flagged for review" do
    with_tenant(TENANT) do
      referral = build_referral(estimated_cost: 100, flagged_for_review: true)
      result = Corvid::BudgetAvailabilityService.check(referral, adapter: @budget_adapter)
      refute result.requires_committee_review?
    end
  end

  # -- AuthorizationWizard#committee_threshold --------------------------------

  test "authorization wizard committee threshold returns site param when set" do
    with_tenant(TENANT) do
      with_adapter_site_params(committee_threshold: 10_000) do
        wizard = Corvid::AuthorizationWizard.new(
          patient_identifier: "pt_wiz_elig",
          facility_identifier: FACILITY
        )
        assert_equal 10_000.to_d, wizard.send(:committee_threshold)
      end
    end
  end

  test "authorization wizard committee threshold defaults when site params nil" do
    with_tenant(TENANT) do
      with_adapter_site_params(nil) do
        wizard = Corvid::AuthorizationWizard.new(
          patient_identifier: "pt_wiz_elig",
          facility_identifier: FACILITY
        )
        assert_equal 50_000.to_d, wizard.send(:committee_threshold)
      end
    end
  end

  test "authorization wizard committee threshold defaults when site params lack key" do
    with_tenant(TENANT) do
      with_adapter_site_params({}) do
        wizard = Corvid::AuthorizationWizard.new(
          patient_identifier: "pt_wiz_elig",
          facility_identifier: FACILITY
        )
        assert_equal 50_000.to_d, wizard.send(:committee_threshold)
      end
    end
  end

  private

  def build_referral(estimated_cost: nil, medical_priority: nil, flagged_for_review: false)
    kase = create_case_record(patient_identifier: "pt_elig_#{SecureRandom.hex(3)}", facility_identifier: FACILITY)
    create_referral_record(kase: kase, referral_identifier: "rf_#{SecureRandom.hex(4)}", facility_identifier: FACILITY,
                           estimated_cost: estimated_cost, medical_priority: medical_priority,
                           flagged_for_review: flagged_for_review)
  end

  def with_adapter_site_params(site_params)
    original_get = Corvid.adapter.method(:get_site_params)
    Corvid.adapter.define_singleton_method(:get_site_params) { site_params }
    yield
  ensure
    Corvid.adapter.define_singleton_method(:get_site_params, original_get)
  end
end
